require 'rspec'
require 'json'
require 'open3'
require 'yaml'
require 'bosh/template/test'
require 'tmpdir'
require 'fileutils'
require 'etc'

describe 'credhub job' do
  let(:release) { Bosh::Template::Test::ReleaseDir.new(File.join(File.dirname(__FILE__), '..', '..')) }
  let(:job) { release.job('credhub') }

  describe 'bin/pre-start template' do
    let(:template) { job.template('bin/pre-start') }

    def render_for(provider_type)
      template.render({
                        'credhub' => {
                          'tls' => { 'certificate' => 'some-certificate', 'private_key' => 'some-key' },
                          'encryption' => { 'providers' => [{ 'name' => 'primary', 'type' => provider_type }] }
                        }
                      })
    end

    %w[hsm internal].each do |provider_type|
      it "locks config directories before initialization and hands files to vcap after it with an #{provider_type} provider" do
        script = render_for(provider_type)
        commands = [
          'chown root:vcap "${config_dir}"',
          'chmod 750 "${config_dir}"',
          'chown -R -h root:vcap "${config_dir}"',
          'find "${config_dir}" -type d -exec chmod 750 {} +',
          'find "${config_dir}" -type f -exec chmod 600 {} +',
          '/var/vcap/jobs/credhub/bin/init_key_stores.sh'
        ]
        if provider_type == 'hsm'
          commands << '/var/vcap/jobs/credhub/bin/configure_hsm.sh'
        else
          expect(script).not_to include('/var/vcap/jobs/credhub/bin/configure_hsm.sh')
        end
        commands << 'find "${config_dir}" -type f -exec chown vcap {} + -exec chmod 600 {} +'

        expect(script).to include('config_dir=/var/vcap/jobs/credhub/config')
        positions = commands.map do |command|
          expect(script.scan(command).length).to eq(1)
          script.index(command)
        end
        expect(positions).to eq(positions.sort)
        # vcap must never own a directory under config/, and no glob may hand symlinks to chmod.
        expect(script).not_to match(/chown -R vcap/)
        expect(script).not_to include('config/*')
        # A recursive chmod would grant group read on files during initialization.
        expect(script).not_to include('chmod -R')
      end
    end

    context 'when executing the config permission section', :privileged do
      let(:runtime_user) { Etc.getpwnam('nobody') }
      let(:runtime_group) { Etc.getgrgid(runtime_user.gid).name }

      around do |example|
        skip 'Run as root to exercise ownership changes and the vcap runtime view' unless Process.uid.zero?

        # Under root, macOS TMPDIR is a root-only 0700 directory; /tmp is world-traversable.
        Dir.mktmpdir('credhub-pre-start-', '/tmp') do |directory|
          FileUtils.chmod(0o755, directory)
          @directory = directory
          @job = File.join(directory, 'jobs/credhub')
          @config = File.join(@job, 'config')
          @outside = File.join(directory, 'outside')
          example.run
        end
      end

      def permission_section(provider_type)
        script = render_for(provider_type)
        section = script[script.index('config_dir=')...script.index("printf 'pre-start finished")]
        # Relocate BOSH paths and map vcap to an unprivileged local account.
        section.gsub('/var/vcap', @directory)
               .gsub('root:vcap', "root:#{runtime_group}")
               .gsub('chown vcap ', "chown #{runtime_user.name} ")
      end

      def write_stub(name, body)
        path = File.join(@job, 'bin', name)
        File.write(path, "#!/bin/bash\nset -eu\n#{body}\n")
        File.chmod(0o755, path)
      end

      def run_as_runtime_user(command)
        Open3.capture3('sh', '-c', command, uid: runtime_user.uid, gid: runtime_user.gid)
      end

      def mode(path)
        File.lstat(path).mode & 0o777
      end

      # Fails if any rendered file under config/ grants group or other access when initialization starts.
      def files_private_check
        "if [ -n \"$(find '#{@config}' -type f -perm /077 -print -quit)\" ]; then " \
          "echo 'config files are group/other accessible during initialization' >&2; exit 3; fi"
      end

      def prepare_config_tree
        FileUtils.mkdir_p([File.join(@config, 'application'), File.join(@job, 'bin'), @outside])
        write_rendered_files
        outside_file = add_outside_links
        # State left by earlier releases: config/ owned by vcap.
        [@config, File.join(@config, 'application')].each do |dir|
          FileUtils.chown(runtime_user.name, nil, dir)
          File.chmod(0o700, dir)
        end
        outside_file
      end

      # Rendered files start world-readable so the test proves pre-start tightens them.
      def write_rendered_files
        { 'application/server.yml' => 'server: {}', 'log4j2.properties' => 'rendered' }.each do |name, body|
          path = File.join(@config, name)
          File.write(path, body)
          File.chmod(0o644, path)
        end
      end

      # Symlinks in config/ pointing to root-owned files outside the job.
      def add_outside_links
        outside_file = File.join(@outside, 'shadow')
        File.write(outside_file, 'outside')
        File.chmod(0o644, outside_file)
        File.chmod(0o755, @outside)
        File.symlink(outside_file, File.join(@config, 'link.jks'))
        File.symlink(@outside, File.join(@config, 'application', 'link-dir'))
        outside_file
      end

      def run_permission_section(provider_type)
        Open3.capture3('bash', '-c', "set -euo pipefail\n#{permission_section(provider_type)}")
      end

      %w[hsm internal].each do |provider_type|
        it "keeps files private when initialization fails with an #{provider_type} provider" do
          prepare_config_tree
          write_stub('init_key_stores.sh', "#{files_private_check}\nexit 1")
          write_stub('configure_hsm.sh', 'exit 1')

          _stdout, stderr, status = run_permission_section(provider_type)
          expect(status.exitstatus).to eq(1), stderr

          %w[log4j2.properties application/server.yml].each do |name|
            path = File.join(@config, name)
            expect(File.stat(path).uid).to eq(0), name
            expect(mode(path)).to eq(0o600), name
          end
        end

        it "leaves symlink targets untouched and config unwritable by vcap with an #{provider_type} provider" do
          outside_file = prepare_config_tree
          # Stand-ins for the initialization scripts: root creates files, as the real ones do.
          write_stub('init_key_stores.sh', "#{files_private_check}\numask 022; printf key > '#{@config}/priv.key'")
          write_stub('configure_hsm.sh', "umask 022; printf hsm > '#{@config}/hsm_cert.pem'")

          _stdout, stderr, status = run_permission_section(provider_type)
          expect(status.success?).to be(true), stderr

          [@config, File.join(@config, 'application')].each do |dir|
            expect(File.stat(dir).uid).to eq(0)
            expect(File.stat(dir).gid).to eq(runtime_user.gid)
            expect(mode(dir)).to eq(0o750)
          end
          files = %w[priv.key log4j2.properties application/server.yml]
          files << 'hsm_cert.pem' if provider_type == 'hsm'
          files.each do |name|
            path = File.join(@config, name)
            expect(File.stat(path).uid).to eq(runtime_user.uid), name
            expect(mode(path)).to eq(0o600), name
          end
          expect(File.exist?(File.join(@config, 'hsm_cert.pem'))).to be(false) unless provider_type == 'hsm'

          expect(File.symlink?(File.join(@config, 'link.jks'))).to be(true)
          expect(File.symlink?(File.join(@config, 'application', 'link-dir'))).to be(true)
          expect(File.stat(outside_file).uid).to eq(0)
          expect(mode(outside_file)).to eq(0o644)
          expect(File.stat(@outside).uid).to eq(0)
          expect(mode(@outside)).to eq(0o755)

          stdout, _stderr, status = run_as_runtime_user("cat '#{@config}/priv.key'")
          expect(status.success?).to be(true)
          expect(stdout).to eq('key')
          [@config, File.join(@config, 'application')].each do |dir|
            _stdout, _stderr, status = run_as_runtime_user("ln -s /etc/hosts '#{dir}/new-entry'")
            expect(status.success?).to be(false), "#{dir} is writable by the runtime user"
          end
        end
      end
    end

    context 'when both keys and providers are nested arrays' do
      it 'flattens them into two arrays' do
        manifest = {
          'credhub' => {
            'tls' => {
              'certificate' => 'some-certificate',
              'private_key' => 'some-key'
            },
            'encryption' => {
              'providers' => [
                [
                  {
                    'name' => 'some-internal-provider',
                    'type' => 'internal'
                  }
                ],
                []
              ],
              'keys' => [
                [
                  {
                    'provider_name' => 'some-internal-provider',
                    'key_properties' => 'some-properties',
                    'active' => true
                  }
                ],
                []
              ]
            }
          }
        }
        expect { template.render(manifest) }.not_to raise_error
      end
    end
  end
end
