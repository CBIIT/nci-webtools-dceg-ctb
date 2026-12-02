require "minitest/autorun"
require "yaml"
require "tmpdir"
require "open3"
require "fileutils"
require "json"
require "shellwords"

class MigrationGatesTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  WORKFLOW = YAML.load_file(File.join(ROOT, ".github/workflows/migrate.yml"))
  JOBS = WORKFLOW.fetch("jobs")
  STEPS = JOBS.fetch("Migrate").fetch("steps")
  CONTROLLER_ONLY = "env.MIGRATION_MODE == 'controller'"
  CONTROLLER = File.join(ROOT, "scripts/migration_controller.py")

  def setup
    @tmp = Dir.mktmpdir
    File.symlink(File.join(ROOT, ".github"), File.join(@tmp, ".github"))
    @output = File.join(@tmp, "output")
    @calls = File.join(@tmp, "calls")
    @env = {
      "PATH" => "#{@tmp}:#{ENV.fetch("PATH")}", "CALLS" => @calls,
      "GITHUB_OUTPUT" => @output, "INSTANCE" => "sql-project:region:instance",
      "MIGRATION_MODE" => "controller",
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
    stub("docker", <<~'SH')
      if [[ "$*" == *"SELECT DATABASE()"* ]]; then
        echo verify >> "$CALLS"; exit "${VERIFY_RC:-0}"
      fi
      echo "docker $1" >> "$CALLS"; exit "${DOCKER_RC:-0}"
    SH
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
    ids = %w[verify fence drain backup migrate resume]
    steps = STEPS.select { |s| ids.include?(s["id"]) }
    assert_equal ids, steps.map { |s| s.fetch("id") }
    steps.each do |s|
      if %w[fence drain resume].include?(s["id"])
        assert_equal CONTROLLER_ONLY, s.fetch("if")
        next if extra["MIGRATION_MODE"] == "online"
      else
        assert_nil s["if"], "both modes must require successful preceding steps"
      end
      refute s["continue-on-error"]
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
    {"online" => %w[MIGRATION_DATABASE MIGRATION_REGION], "controller" => %w[GCP_DEV_PROJECT_ID]}.each do |mode, unused|
      env = flags.merge("GITHUB_STEP_SUMMARY" => @output, "MIGRATION_MODE" => mode)
      unused.each { |name| env["HAS_#{name}"] = "false" }
      _, status = Open3.capture2e(env, *args)
      assert status.success?
      log, status = Open3.capture2e(env.merge(flags.transform_values { "false" }), *args)
      refute status.success?
      assert_equal (settings.map(&:last) - unused).sort, log.split("Missing or empty GitHub settings: ").last.split.sort
    end
  end

  def test_missing_maintenance_configuration_stops_before_cloud_calls
    gate = STEPS.find { |s| s["id"] == "target" }
    _, status = Open3.capture2e(@env.merge("MIGRATION_JOB" => ""), "bash", "-ec", gate.fetch("run"))
    refute status.success?
    refute File.exist?(@calls)
  end

  def test_cleanup_failure_blocks_database_and_maintenance_steps
    index = STEPS.index { |s| s["id"] == "cleanup" }
    cleanup = STEPS.fetch(index)
    assert_operator index, :>, STEPS.index { |s| s["id"] == "auth" }
    assert_operator index, :<, STEPS.index { |s| s["name"] == "Start Cloud SQL Auth Proxy" }
    assert_equal CONTROLLER_ONLY, cleanup.fetch("if")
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
    verified, *calls = File.readlines(@calls)
    assert_equal "verify\n", verified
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

  def test_online_exception_is_only_for_dev_and_rejects_mismatched_app_or_sql_projects
    assert_equal "${{ inputs.environment == 'dev' && 'online' || 'controller' }}", WORKFLOW.fetch("env").fetch("MIGRATION_MODE")
    gate = STEPS.find { |s| s["id"] == "target" }
    valid = @env.merge("MIGRATION_MODE" => "online", "MIGRATION_REGION" => "", "MIGRATION_JOB" => "",
                       "APP_PROJECT" => "sql-project", "DEV_PROJECT" => "sql-project")
    [{}, {"DEV_PROJECT" => ""}, {"APP_PROJECT" => "other"}, {"INSTANCE" => "other:region:instance"}].each do |extra|
      _, status = Open3.capture2e(valid.merge(extra), "bash", "-ec", gate.fetch("run"))
      assert_equal extra.empty?, status.success?, extra.inspect
    end
    refute File.exist?(@calls)
  end

  def test_dispatch_schema_is_editable_but_cannot_override_a_non_dev_approval
    gate = STEPS.find { |s| s["id"] == "target" }
    assert_equal "${{ inputs.schema }}", JOBS.fetch("Migrate").fetch("env").fetch("DATABASE")
    assert_equal "${{ vars.MIGRATION_DATABASE }}", gate.fetch("env").fetch("APPROVED_DATABASE")
    dev = {"MIGRATION_MODE" => "online", "APP_PROJECT" => "sql-project", "DEV_PROJECT" => "sql-project"}
    [
      [dev.merge("DATABASE" => "alternate_schema", "APPROVED_DATABASE" => ""), true],
      [dev.merge("DATABASE" => ""), false],
      [dev.merge("DATABASE" => "not a schema"), false],
      [{"DATABASE" => "ctb", "APPROVED_DATABASE" => "other_schema"}, false],
      [{"DATABASE" => "other_schema", "APPROVED_DATABASE" => "other_schema"}, true]
    ].each do |env, expected|
      _, status = Open3.capture2e(@env.merge(env), "bash", "-ec", gate.fetch("run"))
      assert_equal expected, status.success?, env.inspect
    end
    refute File.exist?(@calls)
  end

  def test_online_run_requires_verified_target_and_fresh_backup_with_no_controller_or_recovery_calls
    extra = {"MIGRATION_MODE" => "online", "MIGRATION_JOB" => "", "MIGRATION_REGION" => ""}
    assert_equal "done", gate_sequence(extra)
    calls = File.readlines(@calls, chomp: true)
    assert_equal ["verify", "sql backups create", "sql backups list", "docker run"], calls.map { |c| c.split.first(3).join(" ") }
    assert_includes File.readlines(@output), "id=123\n"
    [["verify", {"VERIFY_RC" => "1"}], ["backup", {"CREATE_RC" => "1"}], ["backup", {"ROWS" => backup_row.sub("42/2", "42/1")}],
     ["backup", {"ROWS" => backup_row.sub("SUCCESSFUL", "RUNNING")}], ["migrate", {"DOCKER_RC" => "1"}]].each do |expected, failure|
      File.write(@calls, "")
      File.write(@output, "")
      assert_equal expected, gate_sequence(extra.merge(failure))
      log = File.read(@calls)
      refute_match(/run jobs|restore/, log)
      refute_includes log, "sql backups" if expected == "verify"
      refute_includes log, "docker run" unless expected == "migrate"
      refute_match(/^id=/, File.read(@output)) unless expected == "migrate"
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

  def discover(extra = {}, *args, input: "")
    stub("gcloud", <<~'SH')
      echo "$*" >> "$CALLS"
      case "$*" in
        "config get-value project") echo app-project;;
        'run jobs list --project=app-project --format=value(name,region)')
          [[ -z "$JOB_WARNING" ]] || echo "WARNING: Some regions did not respond." >&2
          printf 'other-job\tunrelated-region\n'
          for r in ${JOB_REGIONS-job-region}; do printf 'ctb-db-migration-job-id\t%s\n' "$r"; done;;
        'app versions list --project=app-project --service=default --hide-no-traffic --format=value(version.id)') printf 'v1\nv2\n';;
        'app versions describe '*betaSettings.cloud_sql_instances*) echo "sql-project:sql-region:instance";;
        'app versions describe v2 '*envVariables.DATABASE_NAME*) echo "${SECOND_SCHEMA-${SCHEMA-ctb}}";;
        'app versions describe '*envVariables.DATABASE_NAME*) echo "${SCHEMA-ctb}";;
        'app versions describe '*'--format=value(serviceAccount)') echo "${WEB_ACCOUNT-web@app-project.iam.gserviceaccount.com}";;
        'app describe --project=app-project --format=value(serviceAccount)') echo "${APP_ACCOUNT-app-project@appspot.gserviceaccount.com}";;
        'sql instances describe instance --project=sql-project --format=value(databaseVersion)') echo MYSQL_8_0;;
        'sql databases list --project=sql-project --instance=instance --format=value(name)') printf 'mysql\nctb\n';;
        'run regions list --project=app-project --format=value(locationId)') printf 'sql-region\napproved-region\n';;
        'iam service-accounts list --project=app-project --filter=email='*'@app-project.iam.gserviceaccount.com --format=value(email,disabled)')
          printf '%s' "$ACCOUNT_ROW"; exit "${IAM_RC:-0}";;
        'artifacts repositories list --project=app-project --location=all --format=value(name,format,mode)')
          printf 'projects/app-project/locations/us/repositories/release\tDOCKER\tSTANDARD_REPOSITORY\n'
          printf 'projects/app-project/locations/eu/repositories/cache\tDOCKER\tREMOTE_REPOSITORY\n'
          [[ -z "$AR_WARNING" ]] || echo 'WARNING: Failed to list repositories for a location' >&2;;
        'artifacts docker images list us-docker.pkg.dev/app-project/release --project=app-project --include-tags --format=value(package,version,tags.list(separator=","))')
          printf '%s' "$IMAGE_ROWS"; exit "${IMAGES_RC:-0}";;
        "artifacts versions describe $DIGEST --project=${RELEASE_PROJECT:-app-project} --location=us --repository=release --package=team/controller --format=value(annotations.ctb_writer_control)")
          printf '%s' "$RELEASE_PATH";;
        *) exit 99;;
      esac
    SH
    Open3.capture3(@env.merge(extra), "bash", File.join(ROOT, "scripts/discover-migration-settings.sh"), *args, stdin_data: input)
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
    out, _, status = discover({"SCHEMA" => ""})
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

  def prepare(extra = {}, *args, input: "yes\n")
    digest = "sha256:#{"a" * 64}"
    base = "us-docker.pkg.dev/app-project/release"
    rows = "#{base}/web\t#{digest}\tlatest,ctb-migration-approved-old\n#{base}/team/controller\t#{digest}\tv2,ctb-migration-approved"
    fixtures = {"JOB_REGIONS" => "", "DIGEST" => digest, "IMAGE_ROWS" => rows, "RELEASE_PATH" => "/site/bin/fence",
                "ACCOUNT_ROW" => "ctb-migration-controller@app-project.iam.gserviceaccount.com\tFalse"}
    discover(fixtures.merge(extra), "--prepare-job", "--project", "app-project", *args, input: input)
  end

  def test_first_deployment_resolves_exact_create_arguments_without_querying_schema_or_executing
    out, err, status = prepare
    assert status.success?, err
    command = out.lines.grep(/^gcloud /).fetch(0).shellsplit
    assert_equal %w[gcloud run jobs create ctb-db-migration-job-id --project=app-project --region=sql-region] +
      ["--image=us-docker.pkg.dev/app-project/release/team/controller@sha256:#{"a" * 64}"] +
      %w[--service-account=ctb-migration-controller@app-project.iam.gserviceaccount.com
         --command=python3,/app/scripts/migration_controller.py --set-env-vars=CTB_WRITER_CONTROL=/site/bin/fence
         --tasks=1 --parallelism=1 --max-retries=0], command
    refute_match(/DATABASE_NAME|^sql |run jobs (create|deploy|execute|update)|iam .* add-iam-policy-binding/, File.read(@calls))
    out, err, status = prepare({}, "--region", "approved-region")
    assert status.success?, err
    assert_includes out, "--region=approved-region"
  end

  def test_existing_job_never_prepares_a_duplicate_and_incomplete_inventories_do_not_authorize_creation
    out, err, status = prepare({"JOB_REGIONS" => "elsewhere"})
    assert status.success?, err
    assert_includes out, "already exists"
    refute_match(/^gcloud /, out)
    refute_match(/artifacts|iam |app versions/, File.read(@calls))
    [{"JOB_WARNING" => "1"}, {"AR_WARNING" => "1"}, {"IMAGES_RC" => "1"}, {"IAM_RC" => "1"}].each do |extra|
      out, err, status = prepare(extra)
      refute status.success?, extra.inspect
      assert_match(/inventory|incomplete/i, err)
      refute_match(/^gcloud /, out)
    end
  end

  def test_missing_first_deployment_prerequisites_are_reported_together
    out, err, status = prepare({"ACCOUNT_ROW" => "", "IMAGE_ROWS" => ""})
    refute status.success?
    assert_includes err, "No enabled dedicated runtime identity"
    assert_includes err, "No ctb-migration-approved release"
    assert_includes out, "Proposed REGION=sql-region"
    refute_match(/^gcloud /, out)
  end

  def test_reviewed_shared_release_and_already_provisioned_identity_need_no_duplicate_resources
    image = "us-docker.pkg.dev/shared-project/release/team/controller@sha256:#{"a" * 64}"
    account = "site-controller@app-project.iam.gserviceaccount.com"
    out, err, status = prepare({"RELEASE_PROJECT" => "shared-project", "ACCOUNT_ROW" => account},
                               "--image", image, "--runtime-account", account)
    assert status.success?, err
    assert_includes out, "--image=#{image} --service-account=#{account}"
    refute_includes File.read(@calls), "artifacts repositories list"
    [["--image", image.split("@")[0] + ":latest"], ["--runtime-account", "123-compute@developer.gserviceaccount.com"],
     ["--runtime-account", "ctb@foreign-project.iam.gserviceaccount.com"]].each do |args|
      out, _, status = prepare({}, *args)
      refute status.success?
      refute_match(/^gcloud /, out)
    end
  end

  def test_rejects_ambiguous_or_invalid_releases_wrong_identity_and_unconfirmed_region
    image = "us-docker.pkg.dev/app-project/release/team/controller"
    digest = "sha256:#{"a" * 64}"
    approved = "#{image}\t#{digest}\tctb-migration-approved"
    [{"IMAGE_ROWS" => "#{approved}\n#{approved.sub('team/controller', 'other')}"},
     {"IMAGE_ROWS" => approved.sub(digest, "latest")}, {"IMAGE_ROWS" => approved.sub("/app-project/", "/other-project/")},
     {"RELEASE_PATH" => ""}, {"RELEASE_PATH" => "bin/fence"}, {"RELEASE_PATH" => "/site/../wrong"},
     {"RELEASE_PATH" => "/bin/fence,OTHER=value"}, {"ACCOUNT_ROW" => "other@app-project.iam.gserviceaccount.com"},
     {"ACCOUNT_ROW" => "ctb-migration-controller@app-project.iam.gserviceaccount.com\tTrue"},
     {"WEB_ACCOUNT" => "ctb-migration-controller@app-project.iam.gserviceaccount.com"},
     {"WEB_ACCOUNT" => "", "APP_ACCOUNT" => "ctb-migration-controller@app-project.iam.gserviceaccount.com"},
     {"WEB_ACCOUNT" => "", "APP_ACCOUNT" => ""}].each do |extra|
      out, _, status = prepare(extra)
      refute status.success?, extra.inspect
      refute_match(/^gcloud /, out)
    end
    out, _, status = prepare({}, "--region", "invalid-region")
    refute status.success?
    refute_match(/^gcloud /, out)
    out, _, status = prepare({}, input: "")
    refute status.success?
    refute_match(/^gcloud /, out)
  end
end
