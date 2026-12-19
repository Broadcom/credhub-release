require 'rspec'
require 'open3'
require 'tmpdir'
require 'fileutils'
require 'bosh/template/test'

describe 'credhub job' do
  let(:release) { Bosh::Template::Test::ReleaseDir.new(File.join(File.dirname(__FILE__), '..', '..')) }
  let(:job) { release.job('credhub') }

  describe 'bin/bbr/identify-postgres-server-version template' do
    let(:template) { job.template('bin/bbr/identify-postgres-server-version') }
    let(:password) { %q(s3cr3t:pa\ss'o"rd $HOME `id`) }
    let(:manifest) do
      {
        'credhub' => {
          'data_storage' => {
            'type' => 'postgres',
            'username' => 'credhub-user',
            'password' => password,
            'host' => 'db.example.com',
            'port' => 5432,
            'require_tls' => true
          }
        }
      }
    end
    let(:script) { template.render(manifest) }

    it 'keeps the password out of the environment and the psql command line' do
      expect(script).not_to include('PGPASSWORD')
      script.lines.grep(/export|psql/).each { |line| expect(line).not_to include('s3cr3t') }
      expect(script).to include('export PGPASSFILE="${pgpass_dir}/pgpass"')
    end

    it 'is valid bash' do
      _stdout, stderr, status = Open3.capture3('bash', '-n', stdin_data: script)
      expect(status.success?).to be(true), stderr
    end

    it 'gives psql a private password file on the run dir and removes it on exit' do
      Dir.mktmpdir('credhub-pgpass-') do |root|
        psql_dir = File.join(root, 'packages/database-backup-restorer-postgres-9.4/bin')
        FileUtils.mkdir_p([psql_dir, File.join(root, 'sys/run')])
        # The fake psql reports what the real one would see.
        File.write(File.join(psql_dir, 'psql'), <<~FAKE)
          #!/bin/bash
          echo "env_password=${PGPASSWORD-unset}"
          echo "file=${PGPASSFILE}"
          echo "mode=$(stat -c %a "${PGPASSFILE}" 2>/dev/null || stat -f %Lp "${PGPASSFILE}")"
          echo "dir_mode=$(stat -c %a "$(dirname "${PGPASSFILE}")" 2>/dev/null || stat -f %Lp "$(dirname "${PGPASSFILE}")")"
          echo "entry=$(cat "${PGPASSFILE}")"
          echo "args=$*"
        FAKE
        File.chmod(0o755, File.join(psql_dir, 'psql'))

        stdout, stderr, status = Open3.capture3('bash', '-c', script.gsub('/var/vcap', root))
        expect(status.success?).to be(true), stderr

        expect(stdout).to include('env_password=unset')
        pgpass = stdout[/file=(\S+)/, 1]
        expect(pgpass).to start_with(File.join(root, 'sys/run/credhub-pgpass.'))
        expect(stdout).to include('mode=600')
        expect(stdout).to include('dir_mode=700')
        expect(stdout).to include(%q(entry=*:*:*:*:s3cr3t\:pa\\\\ss'o"rd $HOME `id`))
        expect(stdout[/args=.*/]).not_to include('s3cr3t')
        expect(File.exist?(File.dirname(pgpass))).to be(false)
      end
    end
  end
end
