local M = {}

local bridge_version = "3"
local qt_qml_queries = {
  { "qtpaths6", "--query", "QT_INSTALL_QML" },
  { "qmake6", "-query", "QT_INSTALL_QML" },
  { "qmake-qt6", "-query", "QT_INSTALL_QML" },
  { "qtpaths", "--qt-version", "6", "--query", "QT_INSTALL_QML" },
}
local cached_qt_discovery

local function add_unique(paths, seen, path)
  path = vim.fs.normalize(path)
  if not seen[path] then
    seen[path] = true
    paths[#paths + 1] = path
  end
end

local function entries(path)
  local result = vim.fn.readdir(path)
  table.sort(result)
  return result
end

local function qt_qml_import_path(queries)
  local use_cache = queries == nil
  if use_cache and cached_qt_discovery then
    if not cached_qt_discovery.path or vim.fn.isdirectory(cached_qt_discovery.path) == 1 then
      return cached_qt_discovery.path, cached_qt_discovery.error
    end
    cached_qt_discovery = nil
  end
  local failures = {}
  for _, query in ipairs(queries or qt_qml_queries) do
    local executable = vim.fn.exepath(query[1])
    if executable ~= "" then
      local command = vim.deepcopy(query)
      command[1] = executable
      local result = vim.system(command, { text = true, timeout = 500 }):wait(1000)
      local path = result and vim.trim(result.stdout or "") or ""
      if result and result.code == 0 and path ~= "" and vim.fn.isdirectory(path) == 1 then
        local found = vim.fs.normalize(path)
        if use_cache then
          cached_qt_discovery = { path = found }
        end
        return found
      end
      local failure
      if not result or result.code == 124 then
        failure = "timed out"
      elseif result.code ~= 0 then
        failure = "exited with code " .. result.code
        local detail = vim.trim(result.stderr or "")
        if detail ~= "" then
          failure = failure .. ": " .. detail
        end
      elseif path == "" then
        failure = "returned no QML directory"
      else
        failure = "returned missing QML directory " .. path
      end
      failures[#failures + 1] = query[1] .. " " .. failure
    end
  end
  local failure
  if #failures > 0 then
    failure = "Qt QML import discovery: " .. table.concat(failures, ", ")
  elseif use_cache then
    failure = "Qt QML import discovery: no Qt 6 query tool is available"
  end
  if use_cache then
    cached_qt_discovery = { error = failure }
  end
  return nil, failure
end

local function is_quickshell_root(path)
  return vim.fn.filereadable(vim.fs.joinpath(path, "shell.qml")) == 1
    and vim.fn.isdirectory(vim.fs.joinpath(path, "Commons")) == 1
end

local function source_signature(shell_root)
  local parts = { bridge_version, vim.uv.fs_realpath(shell_root) or vim.fs.normalize(shell_root) }
  for _, name in ipairs(entries(shell_root)) do
    parts[#parts + 1] = name
  end
  for _, module in ipairs({ "Commons", "Ui" }) do
    local module_root = vim.fs.joinpath(shell_root, module)
    if vim.fn.isdirectory(module_root) == 1 then
      for _, name in ipairs(entries(module_root)) do
        local path = vim.fs.joinpath(module_root, name)
        local stat = vim.uv.fs_stat(path)
        parts[#parts + 1] = table.concat(
          { module, name, stat and stat.type or "missing", stat and stat.size or 0 },
          ":"
        )
        if stat and stat.type == "file" then
          parts[#parts + 1] = vim.fn.sha256(table.concat(vim.fn.readfile(path, "b"), "\n"))
        end
      end
    end
  end
  return vim.fn.sha256(table.concat(parts, "\n"))
end

local function remove_path(path)
  local stat = vim.uv.fs_lstat(path)
  if not stat then
    return true
  end
  if stat.type == "link" then
    return vim.uv.fs_unlink(path)
  end
  return vim.fn.delete(path, "rf") == 0
end

local function link(source, target)
  local stat = vim.uv.fs_stat(source)
  if not stat then
    return nil, "source path disappeared: " .. source
  end
  ---@diagnostic disable-next-line: missing-fields
  return vim.uv.fs_symlink(source, target, { dir = stat.type == "directory" })
end

-- Static aliases let qmllint inspect properties on grouped QtObjects.
local function tooling_lines(path, module, name, typed_bar)
  local lines = vim.fn.readfile(path)
  local result = {}
  local changed = false
  for _, line in ipairs(lines) do
    local indent, property =
      line:match("^(%s*)readonly%s+property%s+QtObject%s+([%w_]+)%s*:%s*QtObject%s*{%s*$")
    if module == "Commons" and property then
      local object_id = "__omarchy_plugin_dev_" .. property
      result[#result + 1] = indent .. "readonly property alias " .. property .. ": " .. object_id
      result[#result + 1] = indent .. "QtObject {"
      result[#result + 1] = indent .. "  id: " .. object_id
      changed = true
    elseif module == "Ui" and name == "Panel.qml" and typed_bar then
      local replaced, count =
        line:gsub("property QtObject bar: null", "property PluginBarApi bar: null")
      result[#result + 1] = replaced
      changed = changed or count > 0
    else
      result[#result + 1] = line
    end
  end
  return result, changed
end

local function populate_module(shell_root, alias, module)
  local source_root = vim.fs.joinpath(shell_root, module)
  local target_root = vim.fs.joinpath(alias, module)
  if vim.fn.mkdir(target_root, "p") == -1 then
    return nil, "could not create QML tooling module at " .. target_root
  end

  local typed_bar = vim.fn.filereadable(vim.fs.joinpath(source_root, "PluginBarApi.qml")) == 1
  for _, name in ipairs(entries(source_root)) do
    local source = vim.fs.joinpath(source_root, name)
    local target = vim.fs.joinpath(target_root, name)
    if name == "qmldir" then
      -- Keep relative type lookup inside the tooling overlay.
      if vim.fn.writefile(vim.fn.readfile(source), target) ~= 0 then
        return nil, "could not copy QML module definition to " .. target
      end
    elseif name:match("%.qml$") then
      local lines, changed = tooling_lines(source, module, name, typed_bar)
      if changed then
        if vim.fn.writefile(lines, target) ~= 0 then
          return nil, "could not write QML tooling type to " .. target
        end
      else
        local created, create_error = link(source, target)
        if not created then
          return nil, "could not link QML tooling type: " .. tostring(create_error)
        end
      end
    else
      local created, create_error = link(source, target)
      if not created then
        return nil, "could not link QML module file: " .. tostring(create_error)
      end
    end
  end
  return true
end

local function build_bridge(shell_root, alias)
  if not remove_path(alias) or vim.fn.mkdir(alias, "p") == -1 then
    return nil, "could not create QML import bridge at " .. alias
  end

  for _, name in ipairs(entries(shell_root)) do
    if name == "Commons" or name == "Ui" then
      local populated, populate_error = populate_module(shell_root, alias, name)
      if not populated then
        return nil, populate_error
      end
    else
      local source = vim.fs.joinpath(shell_root, name)
      local target = vim.fs.joinpath(alias, name)
      local created, create_error = link(source, target)
      if not created then
        return nil, "could not create QML import bridge: " .. tostring(create_error)
      end
    end
  end
  return true
end

local function namespace_bridge(shell_root, cache_root)
  local canonical = vim.uv.fs_realpath(shell_root) or vim.fs.normalize(shell_root)
  local digest = vim.fn.sha256(canonical):sub(1, 12)
  local root = vim.fs.joinpath(
    cache_root or vim.fn.stdpath("cache"),
    "omarchy-plugin-dev",
    "qml-imports",
    digest
  )
  if vim.fn.mkdir(root, "p") == -1 then
    return nil, "could not create QML import cache at " .. root
  end

  local alias = vim.fs.joinpath(root, "qs")
  local marker = vim.fs.joinpath(root, ".source-signature")
  local signature = source_signature(canonical)
  local current = vim.fn.filereadable(marker) == 1 and vim.fn.readfile(marker)[1] or nil
  if current == signature and vim.fn.isdirectory(alias) == 1 then
    return root
  end

  local created, create_error = build_bridge(canonical, alias)
  if not created then
    remove_path(alias)
    return nil, create_error
  end
  if vim.fn.writefile({ signature }, marker) ~= 0 then
    remove_path(alias)
    return nil, "could not record QML import bridge state at " .. marker
  end
  return root
end

local function core_quickshell_types(quickshell)
  local types = {}
  local core = vim.fs.joinpath(quickshell, "quickshell-core.qmltypes")
  if vim.fn.filereadable(core) == 1 then
    for _, line in ipairs(vim.fn.readfile(core)) do
      local name = line:match('^%s*name:%s*"([^"]+)"')
      if name then
        types[name] = true
      end
    end
  end
  return types
end

-- A module needs the core Quickshell module when one of its types extends a
-- core type such as PostReloadHook.
local function lacks_core_dependency(module_root, core_types)
  local typeinfo
  for _, line in ipairs(vim.fn.readfile(vim.fs.joinpath(module_root, "qmldir"))) do
    if line:match("^depends%s+Quickshell%s*$") then
      return false
    end
    typeinfo = typeinfo or line:match("^typeinfo%s+(%S+)")
  end
  local types = typeinfo and vim.fs.joinpath(module_root, typeinfo)
  if not types or vim.fn.filereadable(types) ~= 1 then
    return false
  end
  for _, line in ipairs(vim.fn.readfile(types)) do
    local prototype = line:match('^%s*prototype:%s*"([^"]+)"')
    if prototype and core_types[prototype] then
      return true
    end
  end
  return false
end

local function mirror_module(source, target)
  if vim.fn.mkdir(target, "p") == -1 then
    return nil, "could not create QML module mirror at " .. target
  end
  for _, name in ipairs(entries(source)) do
    local source_path = vim.fs.joinpath(source, name)
    local target_path = vim.fs.joinpath(target, name)
    if name == "qmldir" then
      local lines = vim.fn.readfile(source_path)
      lines[#lines + 1] = "depends Quickshell"
      if vim.fn.writefile(lines, target_path) ~= 0 then
        return nil, "could not write QML module definition to " .. target_path
      end
    else
      local created, create_error = link(source_path, target_path)
      if not created then
        return nil, "could not link QML module file: " .. tostring(create_error)
      end
    end
  end
  return true
end

-- Some Quickshell packages omit `depends Quickshell` from submodules whose
-- types extend core types, so qmllint and qmlls cannot resolve them (for
-- example GlobalShortcut). Mirror those modules with the dependency added;
-- tooling must search the mirror before the Qt directory, hence --bare.
local function quickshell_overlay(qt_path, cache_root)
  local quickshell = vim.fs.joinpath(qt_path, "Quickshell")
  if vim.fn.isdirectory(quickshell) ~= 1 then
    return nil
  end
  local core_types = core_quickshell_types(quickshell)
  local modules = {}
  for name, kind in vim.fs.dir(quickshell, { depth = 4 }) do
    if kind == "file" and name ~= "qmldir" and vim.fs.basename(name) == "qmldir" then
      local relative = vim.fs.dirname(name)
      if lacks_core_dependency(vim.fs.joinpath(quickshell, relative), core_types) then
        modules[#modules + 1] = relative
      end
    end
  end
  if #modules == 0 then
    return nil
  end
  table.sort(modules)

  local canonical = vim.uv.fs_realpath(qt_path) or vim.fs.normalize(qt_path)
  local root = vim.fs.joinpath(
    cache_root or vim.fn.stdpath("cache"),
    "omarchy-plugin-dev",
    "qt-overlay",
    vim.fn.sha256(canonical):sub(1, 12)
  )
  if not remove_path(root) then
    return nil, "could not reset the Quickshell module overlay at " .. root
  end
  for _, relative in ipairs(modules) do
    local mirrored, mirror_error = mirror_module(
      vim.fs.joinpath(quickshell, relative),
      vim.fs.joinpath(root, "Quickshell", relative)
    )
    if not mirrored then
      return nil, mirror_error
    end
  end
  return root
end

---@param opts? { cache_root?: string, qt_qml_queries?: string[][] }
---@return string[] paths, string? error, boolean? bare
function M.import_paths(opts)
  opts = opts or {}
  local paths = {}
  local seen = {}
  local errors = {}
  local bare = false
  local qt_path, qt_error = qt_qml_import_path(opts.qt_qml_queries)
  if qt_path then
    local overlay, overlay_error = quickshell_overlay(qt_path, opts.cache_root)
    if overlay then
      add_unique(paths, seen, overlay)
      bare = true
    elseif overlay_error then
      errors[#errors + 1] = overlay_error
    end
    add_unique(paths, seen, qt_path)
  elseif qt_error then
    errors[#errors + 1] = qt_error
  end
  for _, configured in ipairs(require("omarchy-plugin-dev.config").get().qml_import_paths) do
    if vim.fn.isdirectory(configured) ~= 1 then
      errors[#errors + 1] = "QML import directory is missing: " .. configured
    elseif is_quickshell_root(configured) then
      local bridge, bridge_error = namespace_bridge(configured, opts.cache_root)
      if bridge then
        add_unique(paths, seen, bridge)
      else
        errors[#errors + 1] = bridge_error
      end
    end
    add_unique(paths, seen, configured)
  end
  return paths, #errors > 0 and table.concat(errors, "; ") or nil, bare
end

return M
