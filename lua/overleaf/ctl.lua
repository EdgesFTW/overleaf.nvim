--- Programmatic RPC control surface for external tools and CLI scripts.
--- Exposes synchronous wrappers around Overleaf operations (compile, tree,
--- sync status, main document, rename, delete) to a local CLI script talking
--- to this Neovim instance over its RPC socket.
local config = require('overleaf.config')
local bridge = require('overleaf.bridge')
local project = require('overleaf.project')
local sync = require('overleaf.sync')
local mode = require('overleaf.mode')

local M = {}

local DIR_MODE = tonumber('700', 8)
local FILE_MODE = tonumber('600', 8)

--- Private per-user directory holding session descriptors and build outputs.
--- Matches node/bridge.js downloadDir() so compiled PDFs, logs, and session
--- state share one private directory even when $XDG_RUNTIME_DIR is unset.
---@return string
function M.session_dir()
  local configured = config.get().pdf_dir
  if configured and configured ~= '' then return vim.fn.expand(configured) end
  local tmp = os.getenv('TMPDIR')
  if not tmp or tmp == '' then tmp = '/tmp' end
  tmp = tmp:gsub('/+$', '')
  local uid = vim.uv.getuid and vim.uv.getuid() or 'user'
  return tmp .. '/overleaf-nvim-' .. tostring(uid)
end

---@return string
function M.session_file() return M.session_dir() .. '/session-' .. tostring(vim.uv.getpid()) .. '.json' end

local function write_private_file(path, content)
  local dir = vim.fn.fnamemodify(path, ':h')
  vim.fn.mkdir(dir, 'p', DIR_MODE)
  pcall(vim.uv.fs_chmod, dir, DIR_MODE)
  local tmp = path .. '.tmp.' .. tostring(vim.uv.getpid())
  local fd, err = vim.uv.fs_open(tmp, 'w', FILE_MODE)
  if not fd then return false, err end
  local ok_chmod, chmod_err = vim.uv.fs_fchmod(fd, FILE_MODE)
  if not ok_chmod then
    vim.uv.fs_close(fd)
    os.remove(tmp)
    return false, chmod_err
  end
  local written, write_err = vim.uv.fs_write(fd, content, 0)
  vim.uv.fs_close(fd)
  if not written then
    os.remove(tmp)
    return false, write_err
  end
  local renamed, rename_err = os.rename(tmp, path)
  if not renamed then
    os.remove(tmp)
    return false, rename_err
  end
  return true
end

--- Record this Neovim session's RPC address and connected project metadata.
---@param state table overleaf._state
function M.write_session(state)
  local server = vim.v.servername
  if not server or server == '' then return end
  if not (state and state.connected and state.project_id) then return end
  local payload = vim.json.encode({
    pid = vim.uv.getpid(),
    server = server,
    project_id = state.project_id,
    project_name = state.project_name,
    sync_dir = sync._sync_dir,
  })
  local ok, err = write_private_file(M.session_file(), payload .. '\n')
  if not ok then config.log('warn', 'Could not write overleaf session state: %s', tostring(err)) end
end

--- Remove this Neovim session's descriptor if present.
function M.remove_session() pcall(os.remove, M.session_file()) end

--- Persist the latest compile log next to the compiled PDF.
---@param project_name string|nil
---@param log_text string
---@return string|nil path
function M.write_compile_log(project_name, log_text)
  local base = (project_name or 'output'):gsub('[^%w%-_%.%s]', '_')
  local path = M.session_dir() .. '/overleaf_' .. base .. '.log'
  local ok, err = write_private_file(path, log_text or '')
  if not ok then
    config.log('warn', 'Could not save compile log %s: %s', path, tostring(err))
    return nil
  end
  return path
end

--- Parse LaTeX errors and warnings from a compile log independent of open buffers.
---@param log_text string
---@return table { errors = table[], warnings = table[] }
function M.parse_log_summary(log_text)
  local errors = {}
  local warnings = {}
  if type(log_text) ~= 'string' or #log_text == 0 then return { errors = errors, warnings = warnings } end

  local file_stack = {}
  local current_file = nil
  local lines = vim.split(log_text, '\n', { plain = true })
  local i = 1
  while i <= #lines do
    local line = lines[i]

    for char in line:gmatch('[%(%)][^%(%)]*') do
      if char:sub(1, 1) == '(' then
        local fname = char:sub(2):match('^%s*([^%s%)]+)')
        if fname and fname:match('%.[a-zA-Z]+$') then
          table.insert(file_stack, current_file)
          current_file = fname
        end
      elseif char:sub(1, 1) == ')' then
        current_file = table.remove(file_stack)
      end
    end

    if line:match('^!') then
      local msg = line:sub(3)
      local lnum = nil
      for j = i + 1, math.min(i + 5, #lines) do
        local ln = lines[j]:match('^l%.(%d+)')
        if ln then
          lnum = tonumber(ln)
          break
        end
      end
      table.insert(errors, { file = current_file, line = lnum, message = msg })
    end

    local warn_msg = line:match('LaTeX Warning:%s*(.*)')
    if warn_msg then
      local ln = warn_msg:match('on input line (%d+)')
      table.insert(warnings, { file = current_file, line = ln and tonumber(ln) or nil, message = warn_msg })
    end

    i = i + 1
  end

  return { errors = errors, warnings = warnings }
end

local function find_entry_by_path(path)
  if type(path) ~= 'string' or path == '' then return nil end
  local normalized = path:gsub('^/+', ''):gsub('/+$', '')
  for _, entry in ipairs(project._project_tree or {}) do
    if entry.path:gsub('^/+', ''):gsub('/+$', '') == normalized then return entry end
  end
  return nil
end

local function root_doc_path(state)
  if not state.root_doc_id then return nil end
  for _, entry in ipairs(project._project_tree or {}) do
    if entry.id == state.root_doc_id then return entry.path end
  end
  return nil
end

local function require_connected(overleaf)
  if not overleaf._state.connected then return nil, 'Not connected to an Overleaf project' end
  return overleaf._state
end

function M.status()
  local overleaf = require('overleaf')
  local state = overleaf._state
  local mirror = sync.active() and sync.status(project._project_tree, { silent = true }) or nil
  return {
    ok = true,
    connected = state.connected == true,
    project_id = state.project_id,
    project_name = state.project_name,
    sync_dir = sync._sync_dir,
    mode = mode.get(),
    root_doc = root_doc_path(state),
    pdf_path = state.pdf_path,
    log_path = state.log_path,
    build_id = state.build_id,
    sync = mirror,
  }
end

function M.sync_status()
  local overleaf = require('overleaf')
  local _, err = require_connected(overleaf)
  if err then return { ok = false, error = err } end
  if not sync.active() then return { ok = false, error = 'File sync is not enabled (set sync_dir in config)' } end
  local res = sync.status(project._project_tree, { silent = true })
  return {
    ok = true,
    sync_dir = sync._sync_dir,
    disk_only = res.disk_only,
    missing_on_disk = res.missing_on_disk,
    held = res.held,
  }
end

function M.tree()
  local overleaf = require('overleaf')
  local state, err = require_connected(overleaf)
  if err then return { ok = false, error = err } end
  local entries = {}
  for _, row in ipairs(project.display_rows()) do
    local e = row.entry
    table.insert(entries, {
      id = e.id,
      name = e.name,
      path = e.path,
      type = e.type,
      is_main = e.id == state.root_doc_id,
    })
  end
  return { ok = true, entries = entries }
end

function M.main(path, timeout_ms)
  local overleaf = require('overleaf')
  local state, err = require_connected(overleaf)
  if err then return { ok = false, error = err } end
  if not path or path == '' then return { ok = true, main = root_doc_path(state) } end
  if not mode.writable() then return { ok = false, error = 'Cannot change main document in ' .. mode.get() .. ' mode' } end

  local match = project.get_doc_by_path(path)
  if not match then return { ok = false, error = 'No such document: ' .. path } end
  if match.id == state.root_doc_id then return { ok = true, main = match.path, unchanged = true } end

  local done = false
  local req_err = nil
  bridge.request('setRootDoc', {
    cookie = config.get().cookie,
    csrfToken = state.csrf_token,
    projectId = state.project_id,
    rootDocId = match.id,
  }, function(e)
    req_err = e
    done = true
  end)

  if not vim.wait(timeout_ms or 15000, function() return done end, 25) then
    return { ok = false, error = 'Timed out setting main document' }
  end
  if req_err then return { ok = false, error = req_err.message or tostring(req_err) } end

  state.root_doc_id = match.id
  vim.schedule(function() require('overleaf.tree').refresh() end)
  return { ok = true, main = match.path }
end

function M.compile(opts)
  opts = opts or {}
  local overleaf = require('overleaf')
  local state, err = require_connected(overleaf)
  if err then return { ok = false, error = err } end

  local timeout_ms = opts.timeout_ms or 120000
  overleaf._drain_edits(5000)

  local compile_done = false
  local compile_err = nil
  local compile_result = nil

  bridge.request('compile', {
    cookie = config.get().cookie,
    csrfToken = state.csrf_token,
    projectId = state.project_id,
  }, function(e, result)
    compile_err = e
    compile_result = result
    compile_done = true
  end)

  if not vim.wait(timeout_ms, function() return compile_done end, 50) then
    return { ok = false, error = 'Compile timed out' }
  end
  if compile_err then return { ok = false, error = compile_err.message or tostring(compile_err) } end

  state.build_id = compile_result.buildId
  state.clsi_server_id = compile_result.clsiServerId

  local log_text = compile_result.log or ''
  local log_path = M.write_compile_log(state.project_name, log_text)
  state.log_path = log_path
  vim.schedule(function() overleaf._parse_compile_log(log_text) end)

  local download_err = nil
  if compile_result.status == 'success' then
    local dl_done = false
    overleaf._open_pdf(compile_result.outputFiles or {}, compile_result.clsiServerId, function(e)
      download_err = e
      dl_done = true
    end)
    if not vim.wait(math.min(timeout_ms, 60000), function() return dl_done end, 50) then
      download_err = 'Timed out downloading output.pdf'
    end
  end

  local summary = M.parse_log_summary(log_text)
  return {
    ok = compile_result.status == 'success' and download_err == nil,
    status = compile_result.status,
    pdf_path = state.pdf_path,
    log_path = log_path,
    build_id = state.build_id,
    download_error = download_err,
    errors = summary.errors,
    warnings = summary.warnings,
  }
end

function M.delete(path, timeout_ms)
  local overleaf = require('overleaf')
  local state, err = require_connected(overleaf)
  if err then return { ok = false, error = err } end
  if not mode.writable() then return { ok = false, error = 'Cannot delete in ' .. mode.get() .. ' mode' } end

  local entry = find_entry_by_path(path)
  if not entry then return { ok = false, error = 'No such project entry: ' .. tostring(path) } end

  local done = false
  local req_err = nil
  bridge.request('deleteEntity', {
    cookie = config.get().cookie,
    csrfToken = state.csrf_token,
    projectId = state.project_id,
    entityId = entry.id,
    entityType = entry.type,
  }, function(e)
    req_err = e
    done = true
  end)

  if not vim.wait(timeout_ms or 15000, function() return done end, 25) then
    return { ok = false, error = 'Timed out deleting entry' }
  end
  if req_err then return { ok = false, error = req_err.message or tostring(req_err) } end

  overleaf._remove_entity(entry.id)
  vim.schedule(function() require('overleaf.tree').refresh() end)
  return { ok = true, deleted = entry.path, type = entry.type }
end

function M.rename(path, new_name, timeout_ms)
  local overleaf = require('overleaf')
  local state, err = require_connected(overleaf)
  if err then return { ok = false, error = err } end
  if not mode.writable() then return { ok = false, error = 'Cannot rename in ' .. mode.get() .. ' mode' } end
  if type(new_name) ~= 'string' or new_name == '' or new_name:find('/', 1, true) then
    return { ok = false, error = 'Invalid new name (must be a non-empty basename)' }
  end

  local entry = find_entry_by_path(path)
  if not entry then return { ok = false, error = 'No such project entry: ' .. tostring(path) } end
  if entry.name == new_name then return { ok = true, old_path = entry.path, new_path = entry.path, unchanged = true } end

  local done = false
  local req_err = nil
  bridge.request('renameEntity', {
    cookie = config.get().cookie,
    csrfToken = state.csrf_token,
    projectId = state.project_id,
    entityId = entry.id,
    entityType = entry.type,
    newName = new_name,
  }, function(e)
    req_err = e
    done = true
  end)

  if not vim.wait(timeout_ms or 15000, function() return done end, 25) then
    return { ok = false, error = 'Timed out renaming entry' }
  end
  if req_err then return { ok = false, error = req_err.message or tostring(req_err) } end

  local old_path = entry.path
  local updated = overleaf._rename_entry(entry.id, new_name)
  vim.schedule(function() require('overleaf.tree').refresh() end)
  return { ok = true, old_path = old_path, new_path = updated and updated.path or old_path }
end

--- Single RPC entrypoint invoked by scripts/overleaf-ctl.lua.
---@param cmd string
---@param args table|nil
---@return table
function M.dispatch(cmd, args)
  args = args or {}
  if cmd == 'status' then return M.status() end
  if cmd == 'sync-status' then return M.sync_status() end
  if cmd == 'tree' then return M.tree() end
  if cmd == 'main' then return M.main(args.path, args.timeout_ms) end
  if cmd == 'compile' then return M.compile({ timeout_ms = args.timeout_ms }) end
  if cmd == 'delete' then return M.delete(args.path, args.timeout_ms) end
  if cmd == 'rename' then return M.rename(args.path, args.new_name, args.timeout_ms) end
  return { ok = false, error = 'Unknown command: ' .. tostring(cmd) }
end

return M
