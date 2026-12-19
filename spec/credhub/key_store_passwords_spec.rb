require 'rspec'
require 'open3'
require 'yaml'
require 'bosh/template/test'

describe 'credhub job key store passwords' do
  let(:release) { Bosh::Template::Test::ReleaseDir.new(File.join(File.dirname(__FILE__), '..', '..')) }
  let(:job) { release.job('credhub') }
  let(:ca) { "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----" }
  let(:manifest) do
    {
      'credhub' => {
        'tls' => { 'certificate' => ca, 'private_key' => 'key' },
        'encryption' => { 'providers' => [{ 'name' => 'internal', 'type' => 'internal' }] },
        'authentication' => {
          'uaa' => { 'enabled' => true, 'url' => 'https://uaa', 'ca_certs' => [ca] },
          'mutual_tls' => { 'trusted_cas' => [ca] }
        },
        'data_storage' => {
          'type' => 'mysql', 'host' => 'db', 'port' => 3306, 'username' => 'u', 'password' => 'p',
          'require_tls' => true
        }
      }
    }
  end

  def render(name)
    job.template(name).render(manifest)
  end

  it 'starts CredHub with no password in JAVA_TOOL_OPTIONS and no password file sourced' do
    script = render('bin/credhub')
    java_tool_options = script.lines.grep(/JAVA_TOOL_OPTIONS=/).join

    expect(java_tool_options).to include('-Djavax.net.ssl.trustStore=/var/vcap/jobs/credhub/config/trust_store.jks')
    expect(java_tool_options).not_to match(/password/i)
    expect(script).not_to match(/PASSWORD|var-store/)
  end

  it 'renders valid bash for the launcher, pre-start, and key store initialization' do
    %w[bin/credhub bin/pre-start bin/init_key_stores.sh].each do |name|
      _stdout, stderr, status = Open3.capture3('bash', '-n', stdin_data: render(name))
      expect(status.success?).to be(true), "#{name}: #{stderr}"
    end
  end

  it 'gives the bpm process no password in its environment' do
    process = YAML.safe_load(render('config/bpm.yml'))['processes'].first

    expect(process['env'].keys.grep(/password/i)).to be_empty
    expect(process['env'].values.map(&:to_s).grep(/password/i)).to be_empty
  end

  it 'leaves no Spring property that reads a password from the environment' do
    %w[auth-server server spring].each do |name|
      expect(render("config/application/#{name}.yml")).not_to match(/\$\{[A-Z_]*PASSWORD\}/)
    end
  end
end
