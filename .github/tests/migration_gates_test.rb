require "minitest/autorun"
require "yaml"
require "tmpdir"
require "open3"
require "fileutils"

class MigrationGatesTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  STEPS = YAML.load_file(File.join(ROOT, ".github/workflows/migrate.yml"))
              .fetch("jobs").fetch("Migrate").fetch("steps")

  def setup
    @tmp = Dir.mktmpdir
    File.symlink(File.join(ROOT, ".github"), File.join(@tmp, ".github"))
    @output = File.join(@tmp, "output")
    @calls = File.join(@tmp, "calls")
    @env = {
      "PATH" => "#{@tmp}:#{ENV.fetch("PATH")}", "CALLS" => @calls,
      "GITHUB_OUTPUT" => @output, "INSTANCE" => "sql-project:region:instance",
      "APP_PROJECT" => "app-project", "DATABASE" => "ctb", "MAINTENANCE_JOB" => "ctb-control",
      "MAINTENANCE_REGION" => "region", "GITHUB_REPOSITORY" => "org/repo",
      "GITHUB_RUN_ID" => "42", "GITHUB_RUN_ATTEMPT" => "2", "GITHUB_SHA" => "abc123456",
    }
    stub("gcloud", <<~'SH')
      echo "$*" >> "$CALLS"
      case "$1 $2 $3" in
        "sql backups create") exit "${CREATE_RC:-0}";;
        "sql backups list") printf '%s\n' "$ROWS";;
        "run jobs execute") [[ "$4" == "$MAINTENANCE_JOB" ]] && exit "${CONTROL_RC:-0}"; exit 1;;
        *) exit 99;;
      esac
    SH
    stub("docker", 'echo "docker $1" >> "$CALLS"; exit "${DOCKER_RC:-0}"')
  end

  def teardown
    FileUtils.remove_entry(@tmp)
  end

  def stub(name, script)
    path = File.join(@tmp, name)
    File.write(path, "#!/usr/bin/env bash\n#{script}\n")
    File.chmod(0o700, path)
  end

  def gate_sequence(extra = {})
    steps = STEPS.select { |s| %w[drain backup migrate resume].include?(s["id"]) }
    assert_equal %w[drain backup migrate resume], steps.map { |s| s.fetch("id") }
    steps.each do |s|
      assert_nil s["if"], "gate must require successful preceding steps"
      _, status = Open3.capture2e(@env.merge("ROWS" => backup_row, "RUNNER_TEMP" => @tmp).merge(extra),
                                  "bash", "-eo", "pipefail", "-c", s.fetch("run"), chdir: @tmp)
      return s.fetch("id") unless status.success?
    end
    "done"
  end

  def backup_row
    "123\tSUCCESSFUL\tpre-migrate org/repo 42/2 (abc1234)"
  end

  def test_missing_maintenance_configuration_stops_before_cloud_calls
    gate = STEPS.find { |s| s.fetch("name", "") == "Require an explicit target and maintenance control" }
    _, status = Open3.capture2e(@env.merge("MAINTENANCE_JOB" => ""), "bash", "-ec", gate.fetch("run"))
    refute status.success?
    refute File.exist?(@calls)
  end

  def test_good_backup_in_sql_project_precedes_migration_and_release
    assert_equal "done", gate_sequence
    calls = File.readlines(@calls)
    assert_match(/--args=enter,sql-project:region:instance,ctb,org\/repo\/42\/2 --wait/, calls[0])
    assert_match(/sql backups create --project=sql-project --instance=instance/, calls[1])
    assert_match(/sql backups list --project=sql-project --instance=instance/, calls[2])
    assert_equal "docker run\n", calls[3]
    assert_match(/--args=leave,sql-project:region:instance,ctb,org\/repo\/42\/2 --wait/, calls[4])
    assert_includes File.readlines(@output), "id=123\n"
  end

  def test_missing_stale_pending_or_ambiguous_backup_blocks_migration
    ["", backup_row.sub("42/2", "42/1"), backup_row.sub("SUCCESSFUL", "RUNNING"),
     backup_row.sub("123\t", "unknown\t"), "#{backup_row}\n#{backup_row}"].each do |rows|
      File.write(@calls, "")
      assert_equal "backup", gate_sequence("ROWS" => rows)
      refute_match(/docker run|--args=leave/, File.read(@calls))
      refute_match(/^id=/, File.read(@output))
    end
  end

  def test_failed_drain_or_create_stops_before_migration
    assert_equal "drain", gate_sequence("CONTROL_RC" => "1")
    refute_match(/sql backups|docker run|--args=leave/, File.read(@calls))
    assert_equal "backup", gate_sequence("CREATE_RC" => "1")
    refute_match(/sql backups list|docker run|--args=leave/, File.read(@calls))
  end

  def test_failed_migration_does_not_reopen_access
    assert_equal "migrate", gate_sequence("DOCKER_RC" => "1")
    refute_match(/--args=leave/, File.read(@calls))
  end
end
