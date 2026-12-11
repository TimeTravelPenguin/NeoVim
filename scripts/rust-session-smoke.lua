-- Run after normal startup: nvim --headless -i NONE -n '+luafile scripts/rust-session-smoke.lua'
local fixture_dir
local original_cwd = vim.fn.getcwd()
local original_get_clients = vim.lsp.get_clients
local original_notify = vim.notify

local function restore()
  vim.lsp.get_clients = original_get_clients
  vim.notify = original_notify
  pcall(vim.api.nvim_set_current_dir, original_cwd)
end

local function check()
  local server = assert(vim.g.rustaceanvim.server, "Rust configuration was not initialized")
  local session = require "configs.lsp.rust.session"
  local defaults = vim.deepcopy(server.default_settings)
  local original_defaults = vim.deepcopy(defaults)
  fixture_dir = vim.fn.tempname() .. "-rust-session-smoke"
  local workspace = fixture_dir .. "/workspace 'quotes' \"double\" $(literal)"
  local project = workspace .. "/member with spaces"
  local other_workspace = fixture_dir .. "/other-workspace"
  local other_member = other_workspace .. "/another-member"

  local function write(path, lines)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    assert(vim.fn.writefile(lines, path) == 0, "Could not create fixture: " .. path)
  end

  write(workspace .. "/Cargo.toml", { "[workspace]", 'members = ["member with spaces"]' })
  write(project .. "/Cargo.toml", { "[package]", 'name = "fixture"', 'version = "0.1.0"' })
  write(project .. "/.cargo/config.toml", { "[build]", 'target = "thumbv7em-none-eabihf"' })
  write(other_workspace .. "/Cargo.toml", {
    "[package]",
    'name = "other"',
    'version = "0.1.0"',
    "[workspace]",
    'members = ["another-member"]',
  })

  write(other_member .. "/Cargo.toml", { "[package]", 'name = "another-member"', 'version = "0.1.0"' })
  workspace = assert(vim.uv.fs_realpath(workspace))
  project = workspace .. "/member with spaces"
  other_workspace = assert(vim.uv.fs_realpath(other_workspace))
  other_member = other_workspace .. "/another-member"
  vim.api.nvim_set_current_dir(project)
  local baseline = session.settings(workspace, defaults)
  vim.api.nvim_set_current_dir(other_workspace)
  local other_baseline = session.settings(other_workspace, defaults)
  vim.api.nvim_set_current_dir(project)

  local function with_watcher(settings)
    local live_settings = vim.deepcopy(settings)
    live_settings["rust-analyzer"].files = { watcher = "server" }

    return live_settings
  end

  local function fake_client(root, settings, stopped)
    local client = {
      config = { root_dir = root, settings = vim.deepcopy(settings) },
      settings = with_watcher(settings),
      notifications = {},
      requests = {},
    }

    function client:is_stopped()
      return stopped == true
    end

    function client:notify(method, params)
      table.insert(self.notifications, { method = method, params = vim.deepcopy(params) })
      return true
    end

    function client:request(method, params, callback)
      table.insert(self.requests, { method = method, params = params })
      callback(nil)
      return true
    end

    return client
  end

  local active = fake_client(workspace, baseline)
  local same_workspace = fake_client(project .. "/..", baseline)
  local stopped = fake_client(workspace, baseline, true)
  local unrelated = fake_client(other_workspace, other_baseline)
  local clients = { active, same_workspace, stopped, unrelated }
  vim.lsp.get_clients = function(filter)
    if not filter or filter.name ~= "rust-analyzer" then
      return original_get_clients(filter)
    end

    return clients
  end

  vim.notify = function() end

  local context = {
    workspace_root = project .. "/..",
    project_root = project,
    package_name = "fixture",
    workspace_packages = { fixture = true, ["other-member"] = true, dep = true },
    dependency_qualifiers = { dep = "dep_alias" },
    state = { features = {}, all_features = false, no_default_features = false },
  }

  local selected = {
    features = { "fixture/sim-ui", "fixture/quote'\"$; literal", "other-member/simulator", "dep/feature" },
    all_features = false,
    no_default_features = true,
    target = "aarch64-apple-darwin",
    check_target = { kind = "bin", name = "sim-ui 'quotes' \"double\" $(literal)" },
  }

  local original_selected = vim.deepcopy(selected)
  session.apply(context, selected)
  assert(vim.deep_equal(selected, original_selected), "Applying session settings mutated the selection")
  assert(vim.deep_equal(defaults, original_defaults), "Applying session settings mutated the defaults")
  assert(#active.notifications == 1 and #same_workspace.notifications == 1, "Matching live clients were missed")
  assert(#stopped.notifications == 0 and #unrelated.notifications == 0, "Another or stopped workspace was refreshed")
  assert(vim.deep_equal(stopped.settings, with_watcher(baseline)), "Stopped client settings were changed")
  assert(vim.deep_equal(unrelated.settings, with_watcher(other_baseline)), "Unrelated client settings were changed")

  local function assert_updated(client)
    assert(vim.deep_equal(client.settings, client.config.settings), "Live and configured client settings diverged")
    assert(client.settings["rust-analyzer"].files.watcher == "server", "Rustaceanvim's runtime file watcher was lost")
    local notification = client.notifications[#client.notifications]
    assert(notification.method == "workspace/didChangeConfiguration", "Rust Analyzer did not receive configuration")
    assert(vim.deep_equal(notification.params.settings, client.settings), "Notification contained stale settings")
  end

  assert_updated(active)
  assert_updated(same_workspace)
  local configured = active.settings["rust-analyzer"]
  assert(vim.deep_equal(configured.cargo.features, selected.features), "Feature selection was not applied to analysis")
  assert(configured.cargo.noDefaultFeatures == true, "Default features were not disabled")
  assert(configured.cargo.target == selected.target, "Analysis target was not updated")
  assert(configured.check.features == vim.NIL, "Check feature overrides were not cleared")
  assert(configured.check.noDefaultFeatures == vim.NIL, "Check default-feature overrides were not cleared")
  assert(configured.check.targets == vim.NIL, "Check target overrides were not cleared")

  -- Execute the generated shell argv with a Cargo sink to verify quoting and both command paths.
  local tools = fixture_dir .. "/tools"
  write(tools .. "/cargo", { "#!/bin/sh", 'printf \'%s\\n\' "$PWD" "$@"' })
  assert(vim.fn.setfperm(tools .. "/cargo", "rwx------") == 1)

  local function assert_commands(settings, expected_flags, expected_project)
    local rust_analyzer = settings["rust-analyzer"]

    for command, argv in pairs {
      check = rust_analyzer.cargo.buildScripts.overrideCommand,
      clippy = rust_analyzer.check.overrideCommand,
    } do
      local result =
        vim.system(argv, { cwd = fixture_dir, env = { PATH = tools .. ":" .. vim.env.PATH }, text = true }):wait()
      assert(result.code == 0, command .. " shell command failed: " .. result.stderr)
      local received = vim.split(result.stdout, "\n", { trimempty = true })
      local expected = { expected_project or project, command, "--message-format=json", "--keep-going" }
      vim.list_extend(expected, expected_flags)
      assert(
        vim.deep_equal(received, expected),
        command .. " changed Cargo's cwd or arguments: " .. vim.inspect(received)
      )
    end
  end

  assert_commands(active.settings, {
    "--target",
    selected.target,
    "--features",
    "fixture/sim-ui,fixture/quote'\"$; literal,dep_alias/feature",
    "--no-default-features",
    "--bin",
    selected.check_target.name,
  })

  context.state = vim.deepcopy(selected)
  session.apply(context, vim.deepcopy(selected))
  assert(#active.notifications == 1, "Closing an unchanged picker unnecessarily refreshed Rust Analyzer")

  vim.api.nvim_set_current_dir(other_workspace)
  local reloaded = session.settings(workspace, defaults)
  assert(reloaded["rust-analyzer"].files.watcher == "server", "Settings reload lost the runtime file watcher")
  assert(vim.deep_equal(reloaded, active.settings), "Session settings were lost after a cwd change or reload")
  local isolated = session.settings(other_workspace, defaults)["rust-analyzer"]
  assert(isolated.cargo.features == nil and isolated.cargo.target == nil, "Session options leaked to another workspace")

  local other_context = {
    workspace_root = other_workspace,
    project_root = other_member,
    package_name = "another-member",
    workspace_packages = { other = true, ["another-member"] = true },
    state = { features = {}, all_features = false, no_default_features = false },
  }

  session.apply(other_context, vim.deepcopy(other_context.state))
  assert(#unrelated.notifications == 1, "Unchanged selections failed to switch the Cargo package")
  assert_commands(unrelated.settings, {}, other_member)
  assert_updated(unrelated)

  session.apply(other_context, { features = {}, all_features = true, no_default_features = false })
  assert(unrelated.settings["rust-analyzer"].cargo.features == "all", "Independent workspace selection was not saved")
  assert(
    vim.deep_equal(session.settings(workspace, defaults), reloaded),
    "Another workspace replaced the first session"
  )

  local all_targets = {
    features = { "fixture/sim-ui" },
    all_features = true,
    no_default_features = false,
    check_target = { kind = "all" },
  }

  session.apply(context, all_targets)
  assert(active.settings["rust-analyzer"].cargo.features == "all", "All-features analysis selection was lost")
  assert(active.settings["rust-analyzer"].cargo.target == vim.NIL, "Project target was not restored")
  assert_commands(active.settings, { "--all-features", "--all-targets" })
  assert_updated(active)

  local library = {
    features = {},
    all_features = false,
    no_default_features = false,
    check_target = { kind = "lib", name = "fixture" },
  }

  session.apply(context, library)
  assert_commands(active.settings, { "--lib" })
  assert(active.settings["rust-analyzer"].cargo.noDefaultFeatures == false, "Default features were not restored")

  vim.api.nvim_set_current_dir(fixture_dir)
  session.apply(context, nil)
  assert(vim.deep_equal(active.settings, with_watcher(baseline)), "Reset did not restore project defaults")
  assert(
    vim.deep_equal(session.settings(workspace, defaults), with_watcher(baseline)),
    "Reset lost the selected Cargo context or runtime file watcher"
  )
  assert_commands(active.settings, {})
  assert_updated(active)
  assert(
    session.settings(other_workspace, defaults)["rust-analyzer"].cargo.features == "all",
    "Reset cleared an independent workspace session"
  )

  local custom = vim.deepcopy(defaults)
  custom["rust-analyzer"].cargo.configPath = fixture_dir .. "/custom.toml"
  custom["rust-analyzer"].cargo.buildScripts = {
    enable = false,
    overrideCommand = { "custom-build", "argument" },
    invocationStrategy = "per_workspace",
  }

  custom["rust-analyzer"].check.overrideCommand = { "custom-check", "argument" }
  custom["rust-analyzer"].check.invocationStrategy = "per_workspace"
  local original_custom = vim.deepcopy(custom)
  assert(
    vim.deep_equal(session.settings(workspace, custom), with_watcher(custom)),
    "Explicit Cargo overrides were overwritten"
  )
  assert(vim.deep_equal(custom, original_custom), "Caller-owned custom settings were mutated")

  local custom_watcher = vim.deepcopy(custom)
  custom_watcher["rust-analyzer"].files = { watcher = "client" }
  assert(
    vim.deep_equal(session.settings(workspace, custom_watcher), custom_watcher),
    "An explicit file watcher was replaced by the remembered runtime watcher"
  )

  restore()
  assert(vim.fn.delete(fixture_dir, "rf") == 0, "Could not remove temporary fixtures")
  print "PASS: Rust session features, targets, Cargo scopes, live configuration, workspace isolation, reset, and shell argv"
end

vim.defer_fn(function()
  local ok, err = xpcall(check, debug.traceback)
  restore()

  if not ok then
    io.stderr:write(err .. "\n")

    if fixture_dir then
      io.stderr:write("Temporary fixtures retained: " .. fixture_dir .. "\n")
    end

    vim.cmd "cquit 1"
    return
  end

  vim.cmd "qa!"
end, 100)
