require 'rspec'
require 'json'
require 'open3'
require 'yaml'
require 'bosh/template/test'
require 'tmpdir'
require 'fileutils'
require 'openssl'
require 'etc'
require 'shellwords'

describe 'credhub job' do
  let(:release) { Bosh::Template::Test::ReleaseDir.new(File.join(File.dirname(__FILE__), '..', '..')) }
  let(:job) { release.job('credhub') }

  describe 'bin/init_key_stores template' do
    let(:template) { job.template('bin/init_key_stores.sh') }

    context 'when a TLS certificate is provided' do
      let(:manifest) do
        {
          'credhub' => {
            'tls' => {
              'certificate' => 'my-tls-certificate',
              'private_key' => 'my-tls-private-key'
            },
            'authentication' => {
              'uaa' => {
                'ca_certs' => [
                  'my_first_uaa_cert'
                ]
              },
              'mutual_tls' => {
                'trusted_cas' => []
              }
            }
          }
        }
      end

      it 'gives keytool no store password' do
        pem = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----"
        manifest['credhub']['authentication']['uaa']['ca_certs'] = [pem]
        manifest['credhub']['authentication']['mutual_tls']['trusted_cas'] = [pem]
        script = template.render(manifest)
        expect(script.scan('import_trusted_cert -trustcacerts').length).to eq(2)
        expect(script).not_to match(/storepass|PASSWORD|var-store/)
      end

      it 'is valid bash' do
        _stdout, stderr, status = Open3.capture3('bash', '-n', stdin_data: template.render(manifest))
        expect(status.success?).to be(true), stderr
      end
    end

    context 'when executing pre-start' do
      let(:key) { OpenSSL::PKey::RSA.new(2048) }
      let(:ca_key) { OpenSSL::PKey::RSA.new(2048) }
      let(:ca) { certificate(ca_key, 1) }
      let(:leaf) { certificate(key, 2, ca, ca_key) }
      let(:chain) { leaf.to_pem + ca.to_pem }
      let(:runtime_uid) { Process.uid.zero? ? Etc.getpwnam('nobody').uid : Process.uid }
      # chown by name: BSD chown rejects macOS nobody's UID (-2, reported as 4294967294).
      let(:runtime_owner) { Process.uid.zero? ? 'nobody' : Process.uid.to_s }
      let(:manifest) do
        { 'credhub' => {
          'tls' => { 'certificate' => chain, 'private_key' => key.to_pem },
          'authentication' => { 'uaa' => { 'enabled' => false }, 'mutual_tls' => { 'trusted_cas' => [] } }
        } }
      end

      around do |example|
        # Under root, macOS TMPDIR is a root-only 0700 directory that the
        # unprivileged runtime user cannot traverse; /tmp is world-traversable.
        Dir.mktmpdir('credhub-init-', Process.uid.zero? ? '/tmp' : Dir.tmpdir) do |directory|
          @directory = directory
          @config = File.join(directory, 'jobs/credhub/config')
          @tmp = File.join(directory, 'jobs/credhub/tmp')
          FileUtils.chmod(0o755, directory)
          FileUtils.mkdir_p([@config, @tmp])
          File.write(File.join(@config, 'database_ca.pem'), '')
          example.run
        end
      end

      def apply_validity(cert)
        cert.not_before = Time.utc(2020)
        cert.not_after = Time.utc(2040)
      end

      def certificate(public_key, serial, issuer = nil, signing_key = public_key)
        cert = OpenSSL::X509::Certificate.new
        cert.version = 2
        cert.serial = serial
        cert.subject = OpenSSL::X509::Name.parse("/CN=init-test-#{serial}")
        cert.issuer = (issuer || cert).subject
        cert.public_key = public_key.public_key
        apply_validity(cert)
        cert.sign(signing_key, OpenSSL::Digest.new('SHA256'))
        cert
      end

      def execute(*command, **options)
        stdout, stderr, status = Open3.capture3(*command, **options)
        expect(status.exitstatus).to eq(0), "#{command.first} failed: #{stderr}"
        stdout
      end

      def java_home
        configured = ENV.fetch('JAVA_HOME', '')
        return configured if File.executable?(File.join(configured, 'bin', 'keytool'))

        # On macOS /usr/bin/keytool is a launcher stub, not a symlink into a JDK;
        # deriving JAVA_HOME=/usr from it makes the stub re-exec itself forever.
        if RUBY_PLATFORM.include?('darwin')
          home, status = Open3.capture2('/usr/libexec/java_home')
          return home.strip if status.success?
        end

        File.dirname(File.dirname(File.realpath(keytool_on_path)))
      end

      def keytool_on_path
        candidates = ENV.fetch('PATH').split(File::PATH_SEPARATOR).map { |directory| File.join(directory, 'keytool') }
        keytool = candidates.find { |path| File.executable?(path) }
        raise 'A JDK/JRE with keytool on PATH is required' unless keytool

        keytool
      end

      def initialization_script
        # Relocate BOSH paths and map vcap to a real local UID; execute all crypto
        # and filesystem operations. Under root the target UID is unprivileged,
        # so removing a chown is observable rather than masked by the test user.
        template.render(manifest)
                .gsub('/var/vcap/packages/openjdk_25.0/jre', java_home)
                .gsub('/var/vcap', @directory)
                .gsub('chown vcap ', "chown #{runtime_owner} ")
      end

      def initialize_key_stores
        execute('bash', '-c', initialization_script)
      end

      it 'rejects a private key that does not match the leaf before normalization' do
        manifest['credhub']['tls']['private_key'] = ca_key.to_pem

        _stdout, stderr, status = Open3.capture3('bash', '-c', initialization_script)

        expect(status.exitstatus).to eq(1)
        expect(stderr).to include('must be the leaf certificate for credhub.tls.private_key')
        expect(File.read(File.join(@config, 'priv.key')).strip).to eq(ca_key.to_pem.strip)
        expect(File.exist?(File.join(@tmp, 'credhub-key.pk8.pem'))).to be(false)
      end

      it 'rejects a CA-first bundle even when it contains the matching leaf' do
        manifest['credhub']['tls']['certificate'] = ca.to_pem + leaf.to_pem

        _stdout, stderr, status = Open3.capture3('bash', '-c', initialization_script)

        expect(status.exitstatus).to eq(1)
        expect(stderr).to include('must be the leaf certificate for credhub.tls.private_key')
        expect(File.exist?(File.join(@tmp, 'credhub-key.pk8.pem'))).to be(false)
      end

      it 'fails during pre-start when the certificate cannot be parsed' do
        manifest['credhub']['tls']['certificate'] = 'not a certificate'

        _stdout, _stderr, status = Open3.capture3('bash', '-c', initialization_script)

        expect(status.success?).to be(false)
        expect(File.exist?(File.join(@tmp, 'credhub-key.pk8.pem'))).to be(false)
      end

      def expect_private_file(path)
        expect(File.stat(path).mode & 0o777).to eq(0o600)
        expect(File.stat(path).uid).to eq(runtime_uid)
      end

      it 'normalizes the key and retains its certificate chain without any truststores' do
        File.write(File.join(@config, 'cacerts.jks'), 'old identity keystore')

        initialize_key_stores

        pem = File.read(File.join(@config, 'priv.key'))
        expect(pem).to start_with("-----BEGIN PRIVATE KEY-----\n")
        expect(OpenSSL::PKey.read(pem).public_to_der).to eq(key.public_to_der)
        expect(File.read(File.join(@config, 'cert.crt')).strip).to eq(chain.strip)
        expect(Dir.glob(File.join(@config, '*.jks'))).to be_empty
        expect(File.exist?(File.join(@tmp, 'var-store'))).to be(false)
        [File.join(@config, 'cert.crt'), File.join(@config, 'priv.key')].each do |path|
          expect_private_file(path)
        end
      end

      it 'imports every mTLS CA and protects populated truststores across repeated pre-starts' do
        another_ca = certificate(ca_key, 3)
        manifest['credhub']['authentication']['mutual_tls']['trusted_cas'] = [ca.to_pem + another_ca.to_pem, leaf.to_pem]
        manifest['credhub']['authentication']['uaa'] = { 'enabled' => true, 'ca_certs' => [ca.to_pem] }
        File.write(File.join(@config, 'database_ca.pem'), another_ca.to_pem)

        2.times do
          initialize_key_stores
          entries = [
            ['mtls_trust_store', 'mtls_ca-0-0', ca],
            ['mtls_trust_store', 'mtls_ca-0-1', another_ca],
            ['mtls_trust_store', 'mtls_ca-1-0', leaf],
            ['trust_store', 'auth_server_ca0_0', ca],
            ['trust_store', 'database_verify_ca1', another_ca]
          ]
          keytool = File.join(java_home, 'bin', 'keytool')
          entries.each do |store, alias_name, expected_cert|
            path = File.join(@config, "#{store}.jks")
            # No -storepass: the runtime readers load these stores without a password.
            exported = execute(keytool, '-exportcert', '-rfc', '-keystore', path, '-alias', alias_name,
                               stdin_data: '')
            expect(OpenSSL::X509::Certificate.new(exported).to_der).to eq(expected_cert.to_der)
            expect_private_file(path)
          end
        end
      end

      it 'builds truststores that each CredHub reader loads without the password' do
        manifest['credhub']['authentication']['mutual_tls']['trusted_cas'] = [ca.to_pem]
        manifest['credhub']['authentication']['uaa'] = { 'enabled' => true, 'ca_certs' => [ca.to_pem] }
        initialize_key_stores
        check = File.join(@directory, 'TrustStoreCheck.java')
        # The readers: the JVM default (no password), Spring Boot server.ssl (JKS type, no password),
        # and CredHub's UAA client (default type, empty password).
        File.write(check, <<~JAVA)
          import java.io.FileInputStream;
          import java.security.KeyStore;
          import javax.net.ssl.TrustManagerFactory;
          import javax.net.ssl.X509TrustManager;
          public class TrustStoreCheck {
            static int size(String type, String path, char[] password) throws Exception {
              KeyStore store = KeyStore.getInstance(type);
              try (FileInputStream in = new FileInputStream(path)) { store.load(in, password); }
              return store.size();
            }
            public static void main(String[] args) throws Exception {
              TrustManagerFactory factory = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
              factory.init((KeyStore) null);
              int jvm = ((X509TrustManager) factory.getTrustManagers()[0]).getAcceptedIssuers().length;
              System.out.println(jvm + " " + size("JKS", args[0], null) + " " + size(KeyStore.getDefaultType(), args[1], new char[0]));
            }
          }
        JAVA
        trust_store = File.join(@config, 'trust_store.jks')
        output = execute(File.join(java_home, 'bin', 'java'), "-Djavax.net.ssl.trustStore=#{trust_store}",
                         check, File.join(@config, 'mtls_trust_store.jks'), trust_store)
        expect(output.split.map(&:to_i)).to eq([1, 1, 1])
      end

      it 'lets the unprivileged launcher read its private key and truststore', :privileged do
        skip 'Run as root to exercise the pre-start to runtime UID transition' unless Process.uid.zero?

        manifest['credhub']['authentication']['uaa'] = { 'enabled' => true, 'ca_certs' => [ca.to_pem] }
        initialize_key_stores
        private_key = Shellwords.escape(File.join(@config, 'priv.key'))
        trust_store = Shellwords.escape(File.join(@config, 'trust_store.jks'))
        output = execute('bash', '-c', "set -euo pipefail; openssl pkey -in #{private_key} -pubout; " \
                                       "head -c 1 #{trust_store} | wc -c", uid: runtime_uid)
        expect(output).to eq("#{key.public_to_pem}1\n")
      end
    end
  end
end
