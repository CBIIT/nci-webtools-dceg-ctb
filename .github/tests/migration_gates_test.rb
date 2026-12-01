require "minitest/autorun"
require "yaml"
require "tmpdir"
require "open3"
require "fileutils"
require "json"

class MigrationGatesTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  JOBS = YAML.load_file(File.join(ROOT, ".github/workflows/migrate.yml")).fetch("jobs")
  STEPS = JOBS.fetch("Migrate").fetch("steps")
  CONTROLLER = File.join(ROOT, "scripts/migration_controller.py")

  def setup
    @tmp = Dir.mktmpdir
    File.symlink(File.join(ROOT, ".github"), File.join(@tmp, ".github"))
    @output = File.join(@tmp, "output")
    @calls = File.join(@tmp, "calls")
    @env = {
      "PATH" => "#{@tmp}:#{ENV.fetch("PATH")}", "CALLS" => @calls,
      "GITHUB_OUTPUT" => @output, "INSTANCE" => "sql-project:region:instance",
      "APP_PROJECT" => "app-project", "DATABASE" => "ctb", "MIGRATION_JOB" => JOBS.fetch("Migrate").fetch("env").fetch("MIGRATION_JOB"),
      "MIGRATION_REGION" => "region", "GITHUB_REPOSITORY" => "org/repo",
      "GITHUB_RUN_ID" => "42", "GITHUB_RUN_ATTEMPT" => "2", "GITHUB_SHA" => "abc123456",
      "CONTROLLER" => CONTROLLER, "CTB_WRITER_CONTROL" => File.join(@tmp, "writer-control"),
      "PROBES" => File.join(@tmp, "probes"), "REPORT" => JSON.generate(report),
    }
    stub("gcloud", <<~'SH')
      echo "$*" >> "$CALLS"
      case "$1 $2 $3" in
        "sql backups create") exit "${CREATE_RC:-0}";;
        "sql backups list") printf '%s\n' "$ROWS";;
        "run jobs execute")
          [[ "$4" == "$MIGRATION_JOB" ]] || exit 1
          for opt in "$@"; do
            if [[ "$opt" == --args=* ]]; then
              IFS=, read -ra args <<< "${opt#--args=}"
              exec python3 "$CONTROLLER" "${args[@]}"
            fi
          done
          exit 1;;
        *) exit 99;;
      esac
    SH
    stub("writer-control", <<~'SH')
      case "$1" in
        enter) exit "${ENTER_RC:-0}";;
        probe)
          row="$REPORT"
          if [[ -n "$FIRST_REPORT" && ! -f "$PROBES" ]]; then row="$FIRST_REPORT"; fi
          echo "$*" >> "$PROBES"
          printf '%s\n' "$row"
          exit "${PROBE_RC:-0}";;
        leave) exit "${LEAVE_RC:-0}";;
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
    ids = %w[fence drain backup migrate resume]
    steps = STEPS.select { |s| ids.include?(s["id"]) }
    assert_equal ids, steps.map { |s| s.fetch("id") }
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

  def report
    { "connection" => "sql-project:region:instance", "database" => "ctb", "owner" => "org/repo/42/2",
      "fenced" => true, "writers" => %w[web scheduled direct transactions].to_h { |k| [k, "idle"] } }
  end

  def test_preflight_covers_the_settings_consumed_by_the_migration
    migrate = JOBS.fetch("Migrate")
    gate = JOBS.fetch(migrate.fetch("needs")).fetch("steps").first
    settings = migrate.to_s.scan(/\b(secrets|vars)\.(\w+)/).uniq
    checks = settings.to_h { |scope, k| ["HAS_#{k}", "${{ #{scope}.#{k} != '' }}"] }
    assert_equal checks, gate.fetch("env"), "pass only presence flags, never the values"
    flags = checks.keys.to_h { |k| [k, "true"] }
    assert_equal "inputs.operation == 'migrate'", migrate.fetch("if")
    args = ["bash", "-eo", "pipefail", "-c", gate.fetch("run")]
    env = flags.merge("GITHUB_STEP_SUMMARY" => @output)
    _, status = Open3.capture2e(env, *args)
    assert status.success?
    log, status = Open3.capture2e(env.merge(flags.transform_values { "false" }), *args)
    refute status.success?
    assert_equal settings.map(&:last).sort, log.split("Missing or empty GitHub settings: ").last.split.sort
  end

  def test_missing_maintenance_configuration_stops_before_cloud_calls
    gate = STEPS.find { |s| s.fetch("name", "") == "Require an explicit target and maintenance control" }
    _, status = Open3.capture2e(@env.merge("MIGRATION_JOB" => ""), "bash", "-ec", gate.fetch("run"))
    refute status.success?
    refute File.exist?(@calls)
  end

  def test_cleanup_failure_blocks_database_and_maintenance_steps
    index = STEPS.index { |s| s["id"] == "cleanup" }
    cleanup = STEPS.fetch(index)
    assert_operator index, :>, STEPS.index { |s| s["id"] == "auth" }
    assert_operator index, :<, STEPS.index { |s| s["name"] == "Start Cloud SQL Auth Proxy" }
    assert_nil cleanup["if"]
    assert_nil cleanup["continue-on-error"]
    assert_operator cleanup.fetch("timeout-minutes"), :>, 0
    assert_operator index, :<, STEPS.index { |s| s["id"] == "fence" }
  end

  def test_good_backup_in_sql_project_precedes_migration_and_release
    first = report
    first["writers"]["scheduled"] = "busy"
    started = Time.now.to_i
    assert_equal "done", gate_sequence("FIRST_REPORT" => JSON.generate(first))
    assert_equal ["probe sql-project:region:instance ctb org/repo/42/2"] * 2, File.readlines(@env.fetch("PROBES"), chomp: true)
    calls = File.readlines(@calls)
    assert_match(/--args=enter,sql-project:region:instance,ctb,org\/repo\/42\/2 --wait/, calls[0])
    deadline = calls[1][/--task-timeout=120s --args=drain,sql-project:region:instance,ctb,org\/repo\/42\/2,(\d+) --wait/, 1]
    assert_includes (started + 120)..(Time.now.to_i + 120), Integer(deadline)
    assert_match(/sql backups create --project=sql-project --instance=instance/, calls[2])
    assert_match(/sql backups list --project=sql-project --instance=instance/, calls[3])
    assert_equal "docker run\n", calls[4]
    assert_match(/--args=leave,sql-project:region:instance,ctb,org\/repo\/42\/2 --wait/, calls[5])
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

  def test_failed_fence_or_create_stops_before_migration
    assert_equal "fence", gate_sequence("CTB_WRITER_CONTROL" => "")
    refute_match(/--args=drain|sql backups|docker run|--args=leave/, File.read(@calls))
    assert_equal "fence", gate_sequence("ENTER_RC" => "1")
    refute_match(/--args=drain/, File.read(@calls))
    refute_match(/sql backups|docker run|--args=leave/, File.read(@calls))
    assert_equal "backup", gate_sequence("CREATE_RC" => "1")
    refute_match(/sql backups list|docker run|--args=leave/, File.read(@calls))
  end

  def test_unknown_unfenced_incomplete_or_stale_proof_stops_before_backup
    assert_equal "drain", gate_sequence("PROBE_RC" => "1")
    refute_match(/sql backups|docker run|--args=leave/, File.read(@calls))
    r = report
    [r.merge("owner" => "org/repo/42/1"), r.merge("database" => "other"), r.merge("fenced" => false),
     r.merge("writers" => r["writers"].reject { |k, _| k == "transactions" }),
     r.merge("writers" => r["writers"].merge("direct" => "unknown")), nil].each do |bad|
      assert_equal "drain", gate_sequence("REPORT" => JSON.generate(bad))
      refute_match(/sql backups|docker run|--args=leave/, File.read(@calls))
    end
  end

  def test_expired_deadline_cannot_authorize_backup_even_with_idle_report
    stub("date", "echo 0")
    assert_equal "drain", gate_sequence
    refute_match(/sql backups|docker run|--args=leave/, File.read(@calls))
  end

  def test_hung_probe_obeys_remaining_deadline
    stub("writer-control", "exec sleep 20")
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    log, status = Open3.capture2e(@env, "python3", CONTROLLER, "drain", @env["INSTANCE"], "ctb",
                                  "org/repo/42/2", (Time.now.to_i + 2).to_s)
    refute status.success?
    assert_includes log, "Drain deadline expired"
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 6
  end

  def test_failed_migration_does_not_reopen_access
    assert_equal "migrate", gate_sequence("DOCKER_RC" => "1")
    refute_match(/--args=leave/, File.read(@calls))
  end

  def test_failed_release_does_not_report_success
    assert_equal "resume", gate_sequence("LEAVE_RC" => "1")
    assert_match(/--args=leave/, File.readlines(@calls).last)
  end

  def discover(extra = {}, *args)
    stub("gcloud", <<~'SH')
      echo "$*" >> "$CALLS"
      case "$*" in
        "config get-value project") echo app-project;;
        'run jobs list --project=app-project --filter=metadata.name=ctb-db-migration-job-id --format=value(metadata.labels."cloud.googleapis.com/location")')
          echo "${JOB_REGIONS-job-region}";;
        'app versions list --project=app-project --service=default --hide-no-traffic --format=value(version.id)') printf 'v1\nv2\n';;
        'app versions describe '*betaSettings.cloud_sql_instances*) echo "sql-project:sql-region:instance";;
        'app versions describe v2 '*envVariables.DATABASE_NAME*) echo "${SECOND_SCHEMA-${SCHEMA-ctb}}";;
        'app versions describe '*envVariables.DATABASE_NAME*) echo "${SCHEMA-ctb}";;
        'sql instances describe instance --project=sql-project --format=value(databaseVersion)') echo MYSQL_8_0;;
        'sql databases list --project=sql-project --instance=instance --format=value(name)') printf 'mysql\nctb\n';;
        *) exit 99;;
      esac
    SH
    Open3.capture3(@env.merge(extra), "bash", File.join(ROOT, "scripts/discover-migration-settings.sh"), *args)
  end

  def test_discovery_uses_job_region_and_cross_project_sql_attachment
    out, err, status = discover
    assert status.success?, err
    assert_includes out, "APP_PROJECT=app-project"
    assert_includes out, "MIGRATION_REGION=job-region"
    assert_includes out, "SQL_PROJECT=sql-project"
    assert_includes out, "MIGRATION_DATABASE=ctb"
  end

  def test_discovery_requires_schema_evidence_even_with_only_one_candidate
    out, _, status = discover("SCHEMA" => "")
    refute status.success?
    refute_includes out, "MIGRATION_DATABASE="
    file = File.join(@tmp, "approved.env")
    File.write(file, "PRIVATE_VALUE=never-display-this\nexport DATABASE_NAME='ctb' # approved\n")
    out, err, status = discover({"SCHEMA" => ""}, "--env-file", file)
    assert status.success?, err
    assert_includes out, "MIGRATION_DATABASE=ctb"
    refute_includes out + err, "never-display-this"
  end

  def test_discovery_rejects_missing_or_ambiguous_region_and_conflicting_targets
    [{"JOB_REGIONS" => ""}, {"JOB_REGIONS" => "region-a\nregion-b"},
     {"SECOND_SCHEMA" => "other"}, {"SCHEMA" => "missing"}].each do |extra|
      _, _, status = discover(extra)
      refute status.success?, extra.inspect
    end
  end
end
