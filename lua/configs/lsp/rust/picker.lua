local M = {}

local function is_exiting()
  return vim.v.exiting ~= nil and vim.v.exiting ~= vim.NIL
end

function M.open(context, on_apply)
  local draft = vim.deepcopy(context.state)
  draft.features = draft.features or {}

  local buffer = vim.api.nvim_create_buf(false, true)
  local namespace = vim.api.nvim_create_namespace "rust_session_picker"
  local group = vim.api.nvim_create_augroup("rust_session_picker_" .. buffer, { clear = true })
  local window
  local finished = false
  local leaving = false
  local close_mode
  local actions = {}
  local action_lines = {}
  local selected_id = "target"

  local function complete(mode)
    if finished then
      return
    end

    finished = true

    vim.schedule(function()
      pcall(vim.api.nvim_del_augroup_by_id, group)

      if mode == "discard" or leaving or is_exiting() then
        return
      end

      if mode == "reset" then
        on_apply(nil)
      else
        on_apply(vim.deepcopy(draft))
      end
    end)
  end

  local function close(mode)
    if finished then
      return
    end

    close_mode = mode

    if window and vim.api.nvim_win_is_valid(window) then
      local closed, error = pcall(vim.api.nvim_win_close, window, true)

      if not closed then
        close_mode = nil
        vim.notify("Could not close Rust session options: " .. tostring(error), vim.log.levels.ERROR)
        return
      end
    end

    complete(mode)
  end

  local render

  local function update_after_select(update)
    if finished or not vim.api.nvim_win_is_valid(window) then
      return
    end

    update()
    render()
    vim.api.nvim_set_current_win(window)
  end

  local function choose_target()
    local choices = { { label = "Cargo default (project configuration)" } }
    local seen = {}

    local function append_target(target, label)
      if not target or seen[target] then
        return
      end

      seen[target] = true
      table.insert(choices, { label = label or target, target = target })
    end

    append_target(context.host, context.host and ("Host: " .. context.host))

    local installed = {}

    for target, available in pairs(context.installed_targets or {}) do
      if available then
        table.insert(installed, target)
      end
    end

    table.sort(installed)

    for _, target in ipairs(installed) do
      append_target(target, target .. " (installed)")
    end

    local supported = vim.deepcopy(context.targets or {})
    table.sort(supported)

    for _, target in ipairs(supported) do
      append_target(target)
    end

    append_target(draft.target, draft.target and (draft.target .. " (current)"))

    vim.ui.select(choices, {
      prompt = "Rust target (targets are not installed automatically)",
      format_item = function(choice)
        return choice.label
      end,
    }, function(choice)
      if not choice then
        return
      end

      update_after_select(function()
        draft.target = choice.target
      end)
    end)
  end

  local function choose_check_target()
    local choices = {
      { label = "Cargo default" },
      { label = "All Cargo targets", check_target = { kind = "all", name = "" } },
    }

    for _, target in ipairs(context.cargo_targets or {}) do
      table.insert(choices, {
        label = target.label,
        check_target = { kind = target.kind, name = target.name },
      })
    end

    vim.ui.select(choices, {
      prompt = "Cargo target to check",
      format_item = function(choice)
        return choice.label
      end,
    }, function(choice)
      if not choice then
        return
      end

      update_after_select(function()
        draft.check_target = vim.deepcopy(choice.check_target)
      end)
    end)
  end

  local function check_target_label()
    if not draft.check_target then
      return "Cargo default"
    end

    if draft.check_target.kind == "all" then
      return "All Cargo targets"
    end

    for _, target in ipairs(context.cargo_targets or {}) do
      if target.kind == draft.check_target.kind and target.name == draft.check_target.name then
        return target.label
      end
    end

    return draft.check_target.kind .. ": " .. draft.check_target.name
  end

  local function toggle_feature(value)
    local features = {}
    local selected = false

    for _, feature in ipairs(draft.features) do
      if feature == value then
        selected = true
      else
        table.insert(features, feature)
      end
    end

    if not selected then
      table.insert(features, value)
    end

    draft.features = features
  end

  render = function()
    if finished or not vim.api.nvim_buf_is_valid(buffer) then
      return
    end

    local lines = {}
    local highlights = {}
    local selected_line
    actions = {}
    action_lines = {}

    local function append(text, action, id, highlight)
      table.insert(lines, text)
      local line = #lines

      if action then
        actions[line] = { run = action, id = id }
        table.insert(action_lines, line)

        if id == selected_id then
          selected_line = line
        end
      end

      if highlight then
        table.insert(highlights, { line = line, group = highlight })
      end
    end

    append(" Project: " .. context.package_name, nil, nil, "Title")
    append(" Workspace: " .. context.workspace_root, nil, nil, "Comment")

    if context.project_root ~= context.workspace_root then
      append(" Package directory: " .. context.project_root, nil, nil, "Comment")
    end

    append(" Applies to all buffers sharing this Rust LSP, for this Neovim session.", nil, nil, "Comment")
    append ""

    local target_label = draft.target or "Cargo default (project configuration)"

    if draft.target and draft.target == context.host then
      target_label = target_label .. " (host)"
    end

    append(" Target: " .. target_label .. "  >", choose_target, "target")
    append(" Check: " .. check_target_label() .. "  >", choose_check_target, "check_target")
    append(" [" .. (draft.no_default_features and " " or "x") .. "] Default features", function()
      draft.no_default_features = not draft.no_default_features
    end, "default_features")

    append(" [" .. (draft.all_features and "x" or " ") .. "] All features", function()
      draft.all_features = not draft.all_features
    end, "all_features")

    append ""
    append(" Declared features", nil, nil, "Title")

    local selected_features = {}

    for _, feature in ipairs(draft.features) do
      selected_features[feature] = true
    end

    local declared_features = {}

    for _, feature in ipairs(context.features or {}) do
      local feature_option = feature
      declared_features[feature.value] = true

      append(" [" .. (selected_features[feature.value] and "x" or " ") .. "] " .. feature.label, function()
        toggle_feature(feature_option.value)
      end, "feature:" .. feature.value)
    end

    if #(context.features or {}) == 0 then
      append(" (No declared features)", nil, nil, "Comment")
    end

    if draft.all_features then
      append(" All features is on; explicit selections above are kept.", nil, nil, "Comment")
    end

    local retained = {}

    for _, feature in ipairs(draft.features) do
      if not declared_features[feature] then
        table.insert(retained, feature)
      end
    end

    if #retained > 0 then
      append ""
      append(" Other selected features (kept): " .. table.concat(retained, ", "), nil, nil, "Comment")
    end

    append ""
    append(" j/k move   Space/Enter change   q/Esc apply   Ctrl-C discard   r reset", nil, nil, "Comment")

    vim.bo[buffer].modifiable = true
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(buffer, namespace, 0, -1)

    for _, highlight in ipairs(highlights) do
      vim.api.nvim_buf_add_highlight(buffer, namespace, highlight.group, highlight.line - 1, 0, -1)
    end

    vim.bo[buffer].modifiable = false

    if window and vim.api.nvim_win_is_valid(window) then
      vim.api.nvim_win_set_cursor(window, { selected_line or action_lines[1], 0 })
    end
  end

  local width = math.max(1, math.min(104, vim.o.columns - 4))
  local height = math.max(1, math.min(28, vim.o.lines - vim.o.cmdheight - 4))
  window = vim.api.nvim_open_win(buffer, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - vim.o.cmdheight - height - 2) / 2)),
    col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
    style = "minimal",
    border = "rounded",
    title = " Rust session ",
    title_pos = "center",
  })

  vim.bo[buffer].bufhidden = "wipe"
  vim.bo[buffer].swapfile = false
  vim.bo[buffer].filetype = "rust-session"
  vim.wo[window].cursorline = true
  vim.wo[window].wrap = false
  vim.wo[window].scrolloff = 2

  local function select_line(line)
    local action = actions[line]

    if action then
      selected_id = action.id
      vim.api.nvim_win_set_cursor(window, { line, 0 })
    end
  end

  local function move(direction)
    local current_line = vim.api.nvim_win_get_cursor(window)[1]

    if direction > 0 then
      for _, line in ipairs(action_lines) do
        if line > current_line then
          select_line(line)
          return
        end
      end
    else
      for index = #action_lines, 1, -1 do
        local line = action_lines[index]

        if line < current_line then
          select_line(line)
          return
        end
      end
    end
  end

  local function activate()
    local action = actions[vim.api.nvim_win_get_cursor(window)[1]]

    if not action then
      return
    end

    selected_id = action.id
    action.run()
    render()
  end

  local function map(keys, action)
    vim.keymap.set("n", keys, action, { buffer = buffer, nowait = true, silent = true })
  end

  map("j", function()
    move(1)
  end)

  map("<Down>", function()
    move(1)
  end)

  map("k", function()
    move(-1)
  end)

  map("<Up>", function()
    move(-1)
  end)

  map("gg", function()
    select_line(action_lines[1])
  end)

  map("G", function()
    select_line(action_lines[#action_lines])
  end)

  map("<Space>", activate)
  map("<CR>", activate)
  map("q", function()
    close "apply"
  end)

  map("<Esc>", function()
    close "apply"
  end)

  map("<C-c>", function()
    close "discard"
  end)

  map("r", function()
    close "reset"
  end)

  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    pattern = tostring(window),
    once = true,
    callback = function()
      complete(close_mode or "apply")
    end,
  })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    once = true,
    callback = function()
      leaving = true
    end,
  })

  render()

  return window
end

return M
