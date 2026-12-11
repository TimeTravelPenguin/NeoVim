local M = {}
local sessions = {}
local defaults_by_root = {}
local projects_by_root = {}
local opening = false
local picker_window

local function canonical(path)
  return path and (vim.uv.fs_realpath(path) or vim.fs.normalize(path))
end

local function notify(message, level)
  vim.notify(message, level or vim.log.levels.INFO, { title = "Rust session" })
end

local function cargo_command(project_root, command, options)
  local argv = {
    "sh",
    "-c",
    'cd "$1" && shift && exec cargo "$@"',
    "nvim-cargo",
    project_root,
    command,
    "--message-format=json",
    "--keep-going",
  }

  if not options then
    return argv
  end

  if options.target then
    vim.list_extend(argv, { "--target", options.target })
  end

  if options.all_features then
    table.insert(argv, "--all-features")
  elseif #options.features > 0 then
    vim.list_extend(argv, { "--features", table.concat(options.features, ",") })
  end

  if options.no_default_features then
    table.insert(argv, "--no-default-features")
  end

  local selected = options.check_target

  if selected then
    if selected.kind == "all" then
      table.insert(argv, "--all-targets")
    elseif selected.kind == "lib" then
      table.insert(argv, "--lib")
    else
      vim.list_extend(argv, { "--" .. selected.kind, selected.name })
    end
  end

  return argv
end

-- Keep the original Cargo context unless this workspace has a session override.
function M.settings(workspace_root, default_settings)
  local settings = vim.deepcopy(default_settings)
  local root = canonical(workspace_root)
  local session = root and sessions[root]
  local project_root = session and session.project_root or vim.fs.root(vim.fn.getcwd(), { "Cargo.toml" })

  if root then
    defaults_by_root[root] = vim.deepcopy(default_settings)
  end

  if not project_root or not root then
    return settings
  end

  projects_by_root[root] = canonical(project_root)
  local rust_analyzer = settings["rust-analyzer"]
  local cargo = rust_analyzer.cargo
  local config_dir = canonical(project_root)

  -- Cargo merges the hierarchy itself; analysis also needs the member's config.
  while not cargo.configPath and config_dir and config_dir ~= root do
    for _, config_name in ipairs { "config", "config.toml" } do
      local config_path = config_dir .. "/.cargo/" .. config_name

      if vim.uv.fs_stat(config_path) then
        cargo.configPath = config_path
        break
      end
    end

    local parent_dir = vim.fs.dirname(config_dir)
    config_dir = parent_dir ~= config_dir and parent_dir or nil
  end

  local options = session and session.options
  local command_options = options and vim.deepcopy(options)

  if command_options and session.workspace_packages then
    local features = {}

    for _, feature in ipairs(command_options.features) do
      local qualifier, feature_name = feature:match "^([^/]+)/(.+)$"
      local dependency = qualifier and (session.dependency_qualifiers or {})[qualifier]

      if not qualifier or qualifier == session.package_name or not session.workspace_packages[qualifier] then
        table.insert(features, feature)
      elseif dependency then
        table.insert(features, dependency .. "/" .. feature_name)
      end
    end

    command_options.features = features
  end

  cargo.buildScripts = cargo.buildScripts or {}

  if not cargo.buildScripts.overrideCommand then
    cargo.buildScripts.overrideCommand = cargo_command(project_root, "check", command_options)
    cargo.buildScripts.invocationStrategy = cargo.buildScripts.invocationStrategy or "once"
  end

  local check = rust_analyzer.check

  if not check.overrideCommand then
    check.overrideCommand = cargo_command(project_root, check.command or "clippy", command_options)
    check.invocationStrategy = check.invocationStrategy or "once"
  end

  if options then
    cargo.features = options.all_features and "all" or vim.deepcopy(options.features)
    cargo.noDefaultFeatures = options.no_default_features
    cargo.target = options.target or vim.NIL
    -- Check settings must follow the same selections as crate analysis.
    check.features = vim.NIL
    check.noDefaultFeatures = vim.NIL
    check.targets = vim.NIL
  end

  if session and session.watcher and not vim.tbl_get(rust_analyzer, "files", "watcher") then
    rust_analyzer.files = rust_analyzer.files or {}
    rust_analyzer.files.watcher = session.watcher
  end

  return settings
end

function M.apply(context, options)
  local root = canonical(context.workspace_root)
  local previous = sessions[root]
  local same_project = projects_by_root[root] == canonical(context.project_root)

  if options and vim.deep_equal(options, context.state) and same_project then
    return
  end

  if not options and (not previous or not previous.options) and same_project then
    return
  end

  local clients = vim.lsp.get_clients { name = "rust-analyzer" }
  local matching = vim.tbl_filter(function(client)
    return canonical(client.config.root_dir) == root and not client:is_stopped()
  end, clients)

  if #matching == 0 then
    notify("Rust Analyzer stopped while the picker was open. Reopen the picker after it attaches.", vim.log.levels.WARN)
    return
  end

  -- Keep the selected member's Cargo context even when restoring its defaults.
  sessions[root] = {
    project_root = context.project_root,
    package_name = context.package_name,
    workspace_packages = vim.deepcopy(context.workspace_packages),
    dependency_qualifiers = vim.deepcopy(context.dependency_qualifiers),
    options = options and vim.deepcopy(options) or nil,
    watcher = vim.tbl_get(matching[1].settings, "rust-analyzer", "files", "watcher"),
  }

  local settings = M.settings(root, assert(defaults_by_root[root], "Missing Rust session defaults"))

  for _, client in ipairs(matching) do
    local client_settings = vim.deepcopy(settings)
    local analyzer = client_settings["rust-analyzer"]
    local watcher = vim.tbl_get(client.settings, "rust-analyzer", "files", "watcher")

    -- Rustaceanvim injects this after our startup callback. Preserve it on refresh.
    if watcher and not vim.tbl_get(analyzer, "files", "watcher") then
      analyzer.files = analyzer.files or {}
      analyzer.files.watcher = watcher
    end

    -- Neovim answers workspace/configuration from client.settings.
    client.settings = client_settings
    client.config.settings = vim.deepcopy(client_settings)
    client:notify("workspace/didChangeConfiguration", { settings = client_settings })

    if vim.tbl_get(settings, "rust-analyzer", "cargo", "autoreload") == false then
      client:request("rust-analyzer/reloadWorkspace", nil, function(err)
        if err then
          notify(err.message, vim.log.levels.ERROR)
        end
      end)
    end
  end

  notify(options and "Session settings applied; Rust Analyzer is refreshing." or "Restored project defaults.")
end

local function show_picker(bufnr, client, project_root, metadata, toolchain)
  if not vim.api.nvim_buf_is_valid(bufnr) or client:is_stopped() then
    return
  end

  local root = canonical(client.config.root_dir)

  if canonical(metadata.workspace_root) ~= root then
    notify("The current Cargo workspace does not match the attached Rust Analyzer.", vim.log.levels.WARN)
    return
  end

  local packages = vim.tbl_filter(function(package)
    return vim.tbl_contains(metadata.workspace_members, package.id)
  end, metadata.packages)
  local package

  for _, candidate in ipairs(packages) do
    if canonical(vim.fs.dirname(candidate.manifest_path)) == canonical(project_root) then
      package = candidate
      break
    end
  end

  if not package then
    vim.ui.select(packages, {
      prompt = "Rust workspace package",
      format_item = function(candidate)
        return candidate.name
      end,
    }, function(selected)
      if selected then
        M.open(bufnr, vim.fs.dirname(selected.manifest_path))
      end
    end)
    return
  end

  local baseline = defaults_by_root[root]

  if not baseline then
    notify("Restart Rust Analyzer once to load the session settings callback.", vim.log.levels.WARN)
    return
  end

  local configured = baseline["rust-analyzer"]

  if
    vim.tbl_get(configured, "check", "overrideCommand")
    or vim.tbl_get(configured, "cargo", "buildScripts", "overrideCommand")
  then
    notify(
      "Custom Cargo override commands own their arguments; remove them before using this picker.",
      vim.log.levels.WARN
    )
    return
  end

  local cargo = client.settings["rust-analyzer"].cargo or {}
  local current = sessions[root]
  local state = current and vim.deepcopy(current.options)
    or {
      features = type(cargo.features) == "table" and vim.deepcopy(cargo.features) or {},
      all_features = cargo.features == "all",
      no_default_features = cargo.noDefaultFeatures == true,
      target = type(cargo.target) == "string" and cargo.target or nil,
    }

  if current and current.project_root ~= project_root then
    state.check_target = nil
  end

  local features = {}

  for _, name in ipairs(vim.tbl_keys(package.features)) do
    if name ~= "default" then
      table.insert(features, { label = name, value = package.name .. "/" .. name })
    end
  end

  table.sort(features, function(left, right)
    return left.label < right.label
  end)

  local cargo_targets = {}
  local supported_kinds = { bin = true, example = true, test = true, bench = true }

  for _, target in ipairs(package.targets) do
    local kind = target.kind[1]

    if
      vim.tbl_contains(target.crate_types, "lib")
      or vim.tbl_contains(target.crate_types, "proc-macro")
      or vim.tbl_contains(target.crate_types, "rlib")
      or vim.tbl_contains(target.crate_types, "cdylib")
      or vim.tbl_contains(target.crate_types, "staticlib")
      or vim.tbl_contains(target.crate_types, "dylib")
    then
      kind = "lib"
    end

    if kind == "lib" or supported_kinds[kind] then
      local required = target["required-features"] or {}
      local suffix = #required > 0 and (" (requires " .. table.concat(required, ", ") .. ")") or ""
      table.insert(cargo_targets, { kind = kind, name = target.name, label = kind .. ": " .. target.name .. suffix })
    end
  end

  local workspace_packages = {}
  local dependency_qualifiers = {}

  for _, member in ipairs(packages) do
    workspace_packages[member.name] = true
  end

  for _, dependency in ipairs(package.dependencies) do
    dependency_qualifiers[dependency.name] = dependency.rename or dependency.name
  end

  local context = {
    workspace_root = root,
    project_root = project_root,
    package_name = package.name,
    workspace_packages = workspace_packages,
    dependency_qualifiers = dependency_qualifiers,
    features = features,
    targets = toolchain.targets,
    installed_targets = toolchain.installed,
    host = toolchain.host,
    cargo_targets = cargo_targets,
    state = state,
  }

  picker_window = require("configs.lsp.rust.picker").open(context, function(options)
    M.apply(context, options)
  end)
end

function M.open(bufnr, project_root_override)
  if picker_window and vim.api.nvim_win_is_valid(picker_window) then
    vim.api.nvim_set_current_win(picker_window)
    return
  end

  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local client = vim.lsp.get_clients({ bufnr = bufnr, name = "rust-analyzer" })[1]

  if not client then
    notify("Open a Rust file and wait for Rust Analyzer to attach first.", vim.log.levels.WARN)
    return
  end

  if opening then
    return
  end

  local path = vim.api.nvim_buf_get_name(bufnr)
  local project_root = project_root_override or vim.fs.root(path ~= "" and path or vim.fn.getcwd(), { "Cargo.toml" })

  if not project_root then
    notify("No Cargo.toml found for the current buffer.", vim.log.levels.WARN)
    return
  end

  opening = true
  local results = {}
  local pending = 4
  local commands = {
    metadata = { "cargo", "metadata", "--format-version", "1", "--no-deps", "--offline" },
    version = { "rustc", "-vV" },
    targets = { "rustc", "--print", "target-list" },
    installed = { "rustup", "target", "list", "--installed" },
  }

  local function completed(name, result)
    results[name] = result
    pending = pending - 1

    if pending > 0 then
      return
    end

    opening = false

    for _, required in ipairs { "metadata", "version", "targets" } do
      if results[required].code ~= 0 then
        notify("Could not read " .. required .. ": " .. vim.trim(results[required].stderr or ""), vim.log.levels.ERROR)
        return
      end
    end

    local ok, metadata = pcall(vim.json.decode, results.metadata.stdout)

    if not ok then
      notify("Cargo returned invalid metadata: " .. tostring(metadata), vim.log.levels.ERROR)
      return
    end

    local installed = {}

    if results.installed.code == 0 then
      for target in results.installed.stdout:gmatch "[^\r\n]+" do
        installed[target] = true
      end
    end

    show_picker(bufnr, client, project_root, metadata, {
      host = results.version.stdout:match "host: ([^\r\n]+)",
      targets = vim.split(results.targets.stdout, "\n", { trimempty = true }),
      installed = installed,
    })
  end

  for name, argv in pairs(commands) do
    local ok, err = pcall(vim.system, argv, { cwd = project_root, text = true, timeout = 15000 }, function(result)
      vim.schedule(function()
        completed(name, result)
      end)
    end)

    if not ok then
      vim.schedule(function()
        completed(name, { code = -1, stderr = tostring(err) })
      end)
    end
  end
end

function M.setup()
  vim.api.nvim_create_user_command("RustSession", function()
    M.open()
  end, { desc = "Choose session-only Rust features and targets", force = true })
end

return M
