--- Programmatic RPC control surface for external tools and CLI scripts.
--- scripts/overleaf-ctl.lua calls start() over this Neovim's RPC socket and then
--- polls for the result, so a slow compile never blocks the editor.
local config = require('overleaf.config')
local bridge = require('overleaf.bridge')
local project = require('overleaf.project')
local sync = require('overleaf.sync')
local mode = require('overleaf.mode')

local M = {}

local DIR_MODE = tonumber('700', 8)
local FILE_MODE = tonumber('600', 8)
local COMPILE_TIMEOUT_MS = 300000
local REQUEST_TIMEOUT_MS = 30000
local DRAIN_TIMEOUT_MS = 15000
local RESULT_TTL_MS = 600000

--- Private directory holding the session descriptors. It depends only on the
--- user's home, not on pdf_dir, $TMPDIR or $NVIM_APPNAME, so the CLI finds it
--- from any shell. scripts/overleaf-ctl.lua computes the same path.
---@return string
function M.session_dir()
  local state = os.getenv('XDG_STATE_HOME')
  if not state or state == '' then state = vim.uv.os_homedir() .. '/.local/state' end
  return state .. '/overleaf-nvim'
end

---@return string
function M.session_file() return M.session_dir() .. '/session-' .. tostring(vim.uv.getpid()) .. '.json' end

--- Where node/bridge.js downloadDir() puts the PDF; the log goes beside it.
---@return string dir, boolean configured
local function download_dir()
  local configured = config.get().pdf_dir
  if configured and configured ~= '' then return vim.fn.expand(configured), true end
  local tmp = os.getenv('TMPDIR')
  if not tmp or tmp == '' then tmp = '/tmp' end
  local uid = vim.uv.getuid and vim.uv.getuid() or 'user'
  return tmp:gsub('/+$', '') .. '/overleaf-nvim-' .. tostring(uid), false
end

--- Create `dir` for this user only, or check that an existing one is safe: in
--- /tmp somebody else could have made it first.
local function ensure_private_dir(dir)
  local ok, err = pcall(vim.fn.mkdir, dir, 'p', DIR_MODE)
  if not ok then return false, err end
  local stat = vim.uv.fs_lstat(dir)
  local own = stat and stat.type == 'directory' and (not vim.uv.getuid or stat.uid == vim.uv.getuid())
  if own and bit.band(stat.mode, tonumber('022', 8)) == 0 then return true end
  return false, dir .. ' is not a private directory of this user'
end

---@param shared_dir boolean|nil the directory is the user's choice: keep its permissions
local function write_private_file(path, content, shared_dir)
  local dir = vim.fn.fnamemodify(path, ':h')
  if shared_dir then
    pcall(vim.fn.mkdir, dir, 'p', DIR_MODE)
  else
    local safe, dir_err = ensure_private_dir(dir)
    if not safe then return false, dir_err end
  end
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
    sync_dir = sync._sync_dir and vim.fn.fnamemodify(sync._sync_dir, ':p'):gsub('/+$', '') or nil,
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
---@return string|nil error
function M.write_compile_log(project_name, log_text)
  -- The same name as the PDF: see downloadPath() in node/bridge.js.
  local base = ((project_name or 'output') .. '.log'):match('[^/]+$')
  local dir, configured = download_dir()
  local path = dir .. '/overleaf_' .. base
  local ok, err = write_private_file(path, log_text or '', configured)
  if not ok then
    config.log('warn', 'Could not save compile log %s: %s', path, tostring(err))
    return nil, 'Could not save ' .. path .. ': ' .. tostring(err)
  end
  return path
end

-- TeX breaks log lines at 79 characters (max_print_line); join them again.
local function unwrap(log_text)
  local lines = {}
  local wrapped = false
  for _, line in ipairs(vim.split(log_text, '\r?\n')) do
    if wrapped then
      lines[#lines] = lines[#lines] .. line
    else
      table.insert(lines, line)
    end
    wrapped = #line == 79 or vim.fn.strchars(line) == 79
  end
  return lines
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
  local lines = unwrap(log_text)
  local i = 1
  while i <= #lines do
    local line = lines[i]
    local err_file, err_line, err_msg = line:match('^([^%s:]+%.%a+):(%d+): (.*)')
    local source, warn_msg = line:match('(%u%a+ %S+) Warning:%s*(.*)') -- Package natbib, Class foo, LaTeX Font
    if not source or source:match('^LaTeX ') then
      source, warn_msg = nil, line:match('LaTeX Warning:%s*(.*)') or line:match('LaTeX %a+ Warning:%s*(.*)')
    end

    if line:match('^!') then
      local lnum = nil
      for j = i + 1, math.min(i + 20, #lines) do
        if lines[j]:match('^!') then break end
        lnum = tonumber(lines[j]:match('^l%.(%d+)'))
        if lnum then break end
      end
      table.insert(errors, { file = current_file, line = lnum, message = line:sub(3) })
    elseif err_msg then
      table.insert(errors, { file = err_file, line = tonumber(err_line), message = err_msg })
    elseif warn_msg then
      -- Continuation lines start with the package name: "(natbib)    more".
      local name = source and source:match('%S+$')
      local prefix = name and '^%(' .. vim.pesc(name) .. '%)%s*(.*)'
      while prefix and lines[i + 1] and lines[i + 1]:match(prefix) do
        i = i + 1
        warn_msg = warn_msg .. ' ' .. lines[i]:match(prefix)
      end
      table.insert(warnings, {
        file = current_file,
        line = tonumber(warn_msg:match('on input line (%d+)')),
        message = source and source .. ': ' .. warn_msg or warn_msg,
      })
    else
      -- "(./file.tex" opens a file and ")" closes it. Other parentheses are
      -- pushed too, so that their closing one does not end the file.
      for char in line:gmatch('[%(%)][^%(%)]*') do
        if char:sub(1, 1) == '(' then
          table.insert(file_stack, current_file or false)
          local fname = char:sub(2):match('^%s*([^%s%)]+)')
          if fname and fname:match('%.[a-zA-Z]+$') then current_file = fname end
        else
          current_file = table.remove(file_stack) or nil
        end
      end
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

-- Copies kept beside a file whose disk edit clashed with Overleaf's text.
local function conflicts(status)
  return vim.tbl_filter(function(path) return path:match('%.overleaf%-conflict%.%d+$') ~= nil end, status.disk_only)
end

local function failure(message) return { ok = false, error = message } end

local function no_entry(path)
  local hint = 'run "tree" to list the paths'
  if tostring(path):sub(1, 1) == '/' then hint = 'use a path relative to the project, not an absolute one; ' .. hint end
  return failure('Not in the project: "' .. tostring(path) .. '" (' .. hint .. ')')
end

local function read_only(action)
  return failure(
    'Cannot ' .. action .. ' in ' .. mode.get() .. ' mode; switch with ":Overleaf mode editing" if you have edit access'
  )
end

local HTTP_HINTS = {
  [302] = 'the Overleaf login has expired; run :Overleaf connect in Neovim',
  [400] = 'Overleaf refused the request; the name may be invalid or taken',
  [401] = 'the Overleaf login has expired; run :Overleaf connect in Neovim',
  [403] = 'no permission, or the Overleaf login has expired; run :Overleaf connect in Neovim',
  [404] = 'it no longer exists on Overleaf; run "tree" for the current paths',
  [409] = 'the name is taken or the project changed; run "tree" and try again',
  [423] = 'the project is locked by another operation; try again in a moment',
  [429] = 'too many requests; wait a minute and try again',
}
local CODE_HINTS = {
  BRIDGE_DIED = "the plugin's Node.js process stopped; it restarts by itself, so try again in a moment",
  NOT_STARTED = "the plugin's Node.js process is not running; run :Overleaf connect in Neovim",
  TIMEOUT = 'Overleaf did not answer in time and may still finish it; check before repeating',
}

--- Say what failed, the cause as reported, and what to do about it.
---@param action string such as 'rename a.tex'
---@param err table|string bridge error { code, message }
---@return string
function M.explain(action, err)
  local code = type(err) == 'table' and err.code or nil
  local cause = tostring(type(err) == 'table' and (err.message or err.code) or err)
  local status = tonumber(cause:match('status:? (%d%d%d)') or cause:match('failed: (%d%d%d)'))
  -- An error page says nothing useful, and a long body hides what does.
  cause = vim.trim((cause:gsub('%s*<[%a!].*', ''):gsub('%s+', ' ')))
  if #cause > 300 then cause = cause:sub(1, 300) .. '...' end

  local hint = CODE_HINTS[code] or HTTP_HINTS[status]
  if status == 404 and cause:find('^Download') then hint = 'that build is gone from Overleaf; compile again' end
  if not hint and status and status >= 500 then hint = 'Overleaf has a problem; try again in a moment' end
  if not hint and cause:find('Request timeout', 1, true) then hint = CODE_HINTS.TIMEOUT end
  if not hint then
    for _, name in ipairs({
      'ENOTFOUND',
      'EAI_AGAIN',
      'ECONN',
      'EHOSTUNREACH',
      'ENETUNREACH',
      'ETIMEDOUT',
      'socket hang up',
    }) do
      if cause:find(name, 1, true) then hint = 'cannot reach Overleaf; check the network connection' end
    end
  end
  return 'Could not ' .. action .. ': ' .. cause .. (hint and ' (' .. hint .. ')' or '')
end

-- Compile statuses, as Overleaf's own editor explains them.
local COMPILE_STATUS = {
  ['failure'] = 'LaTeX produced no PDF',
  ['exited'] = 'LaTeX stopped unexpectedly and produced no PDF',
  ['timedout'] = 'the compile exceeded the time limit of the Overleaf plan',
  ['terminated'] = 'the compile was stopped',
  ['compile-in-progress'] = 'another compile of this project is running; try again when it is done',
  ['too-recently-compiled'] = 'the project was compiled a moment ago; try again in a few seconds',
  ['autocompile-backoff'] = 'Overleaf is busy; try again in a minute',
  ['unavailable'] = 'the Overleaf compile service is unavailable; try again in a moment',
  ['clsi-maintenance'] = 'the Overleaf compile service is under maintenance; try again later',
  ['project-too-large'] = 'the project is too large for Overleaf to compile',
  ['rate-limited'] = 'too many compiles; wait a few minutes',
  ['validation-problems'] = 'Overleaf rejected the project files (no main document, conflicting paths or too large)',
}

local function compile_error(result, errors)
  if result.status == 'success' then
    return M.explain('download the PDF, although the compile succeeded', result.download_error)
  end
  local status = tostring(result.status)
  local message = 'Compile failed (' .. status .. '): ' .. (COMPILE_STATUS[status] or 'Overleaf gave no reason')
  local first = errors[1]
  if first then
    local place = first.file and first.file .. (first.line and ':' .. first.line or '') .. ': ' or ''
    message = message .. string.format('; %d error(s), first: %s%s', #errors, place, first.message)
  elseif result.log ~= '' and result.log_path then
    message = message .. '; no error recognised, see log_path'
  end
  return message
end

--- Run a callback so that a Lua error in it ends the command with that error
--- instead of leaving the caller to time out.
local function guarded(done, context, fn)
  return function(...)
    local ok, err = pcall(fn, ...)
    if not ok then done(failure(context .. ': ' .. tostring(err))) end
  end
end

-- Every command gets (state, args, done) and calls done(result) once, at once
-- or later. start() has already checked the connection.
local commands = {}

function commands.status(state, _, done)
  done({
    ok = true,
    connected = state.connected == true,
    project_id = state.project_id,
    sync_dir = sync._sync_dir,
    mode = mode.get(),
    root_doc = root_doc_path(state),
    pdf_path = state.pdf_path,
    log_path = state.log_path,
    build_id = state.build_id,
    sync = sync.active() and sync.status(project._project_tree, { silent = true }) or nil,
  })
end

commands['sync-status'] = function(_, _, done)
  if not sync.active() then
    return done(failure('There is no local mirror: set sync_dir in the overleaf.nvim setup'))
  end
  local res = sync.status(project._project_tree, { silent = true })
  done({
    ok = true,
    sync_dir = sync._sync_dir,
    disk_only = res.disk_only,
    missing_on_disk = res.missing_on_disk,
    held = res.held,
    conflicts = conflicts(res),
    sending = #sync.unsent() > 0,
  })
end

function commands.tree(state, _, done)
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
  done({ ok = true, entries = entries })
end

--- Send one project change and refresh the tree when it is done.
local function change(state, action, method, params, done, on_success)
  params.cookie = config.get().cookie
  params.csrfToken = state.csrf_token
  params.projectId = state.project_id
  local project_id = state.project_id
  local broken = 'Overleaf did ' .. action .. ', but updating Neovim failed; run :Overleaf connect there'
  bridge.request(
    method,
    params,
    guarded(done, broken, function(err)
      if err then return done(failure(M.explain(action, err))) end
      if state.project_id ~= project_id then
        return done(failure('Overleaf did ' .. action .. ', but the project was closed in Neovim meanwhile'))
      end
      local result = on_success()
      require('overleaf.tree').refresh()
      done(result)
    end)
  )
end

function commands.main(state, args, done)
  if not args.path or args.path == '' then return done({ ok = true, main = root_doc_path(state) }) end
  if not mode.writable() then return done(read_only('set the main document')) end

  local match = find_entry_by_path(args.path)
  if not match then return done(no_entry(args.path)) end
  if match.type ~= 'doc' then
    return done(failure('The main document must be a text document, but ' .. match.path .. ' is a ' .. match.type))
  end
  if match.id == state.root_doc_id then return done({ ok = true, main = match.path, unchanged = true }) end

  change(state, 'set the main document to ' .. match.path, 'setRootDoc', { rootDocId = match.id }, done, function()
    state.root_doc_id = match.id
    return { ok = true, main = match.path }
  end)
end

function commands.compile(state, args, done)
  local overleaf = require('overleaf')
  local previous_pdf = state.pdf_path
  local broken = 'compile failed inside overleaf.nvim'
  overleaf._drain_edits_async(
    math.min(args.timeout_ms, DRAIN_TIMEOUT_MS),
    guarded(done, broken, function(drained, unsent)
      if not drained then
        return done(
          failure(
            'Not compiled, because edits have not reached Overleaf yet: '
              .. table.concat(vim.list_slice(unsent, 1, 5), ', ')
              .. (#unsent > 5 and ' and ' .. #unsent - 5 .. ' more' or '')
              .. '. Try again in a moment; if it persists, see :messages in Neovim'
          )
        )
      end
      overleaf.compile(
        { timeout_ms = args.timeout_ms },
        guarded(done, broken, function(err, result)
          if err then return done(failure(M.explain('compile', err))) end
          local summary = M.parse_log_summary(result.log)
          local ok = result.status == 'success' and result.download_error == nil
          local mirror = sync.active() and sync.status(project._project_tree, { silent = true }) or nil
          done({
            ok = ok,
            error = not ok and compile_error(result, summary.errors) or nil,
            status = result.status,
            pdf_path = result.pdf_path,
            previous_pdf_path = not result.pdf_path and previous_pdf or nil,
            log_path = result.log_path,
            log_error = result.log_error,
            build_id = result.build_id,
            errors = summary.errors,
            warnings = summary.warnings,
            held = mirror and mirror.held,
            conflicts = mirror and conflicts(mirror),
          })
        end)
      )
    end)
  )
end

function commands.delete(state, args, done)
  if not mode.writable() then return done(read_only('delete')) end
  local entry = find_entry_by_path(args.path)
  if not entry then return done(no_entry(args.path)) end

  local path = entry.path
  if entry.type == 'folder' and not args.recursive then
    for _, other in ipairs(project._project_tree) do
      if other ~= entry and other.path:sub(1, #path) == path then
        return done(failure('Folder ' .. path .. ' is not empty; "delete -r" deletes it with everything in it'))
      end
    end
  end
  change(state, 'delete ' .. path, 'deleteEntity', { entityId = entry.id, entityType = entry.type }, done, function()
    require('overleaf')._remove_entity(entry.id)
    return { ok = true, deleted = path, type = entry.type }
  end)
end

function commands.rename(state, args, done)
  local new_name = args.new_name
  if not mode.writable() then return done(read_only('rename')) end
  if type(new_name) ~= 'string' or new_name == '' or new_name == '.' or new_name == '..' or new_name:find('[/%c]') then
    return done(failure('Invalid new name "' .. tostring(new_name) .. '": give a file name only, without a slash'))
  end
  local entry = find_entry_by_path(args.path)
  if not entry then return done(no_entry(args.path)) end

  -- Overleaf's own rename event may update the entry before the reply arrives.
  local old_path = entry.path
  if entry.name == new_name then
    return done({ ok = true, old_path = old_path, new_path = old_path, unchanged = true })
  end
  local new_path = (old_path:gsub('/$', ''):match('^(.*/)') or '') .. new_name
  if find_entry_by_path(new_path) then
    return done(failure('Cannot rename ' .. old_path .. ': ' .. new_path .. ' already exists in the project'))
  end
  if sync.active() then
    -- The mirror follows the rename and would replace a file that is only there.
    local from = vim.uv.fs_stat(sync._sync_dir .. '/' .. old_path)
    local to = vim.uv.fs_lstat(sync._sync_dir .. '/' .. new_path)
    if to and not (from and from.ino == to.ino and from.dev == to.dev) then
      return done(
        failure(
          'Cannot rename '
            .. old_path
            .. ': the mirror has a local file '
            .. new_path
            .. ' that is not on Overleaf; move it away first'
        )
      )
    end
  end
  local params = { entityId = entry.id, entityType = entry.type, newName = new_name }
  change(state, 'rename ' .. old_path .. ' to ' .. new_name, 'renameEntity', params, done, function()
    require('overleaf')._rename_entry(entry.id, new_name)
    return { ok = true, old_path = old_path, new_path = entry.path }
  end)
end

M._jobs = {} -- id -> { result = table|nil }
M._next_job = 0

--- Start a command without waiting for it.
---@param cmd string
---@param args table|nil { path, new_name, recursive, timeout_ms, project_id }
---@return number job id for poll()
function M.start(cmd, args)
  args = args or {}
  args.timeout_ms = args.timeout_ms or (cmd == 'compile' and COMPILE_TIMEOUT_MS or REQUEST_TIMEOUT_MS)
  local state = require('overleaf')._state
  local project_name = state.project_name

  M._next_job = M._next_job + 1
  local id = M._next_job
  local job = {}
  M._jobs[id] = job

  local function done(result)
    if job.result then return end
    if job.timer then vim.fn.timer_stop(job.timer) end
    result.project_name = project_name
    job.result = result
    -- Collected by poll(); dropped if the caller has gone away.
    vim.fn.timer_start(RESULT_TTL_MS, function() M._jobs[id] = nil end)
  end

  local run = commands[cmd]
  if not run then
    done(failure('Unknown command: ' .. tostring(cmd)))
  elseif not state.connected then
    done(failure('This Neovim is not connected to Overleaf (it may be reconnecting); run :Overleaf connect there'))
  elseif args.project_id and args.project_id ~= state.project_id then
    done(failure('This Neovim has switched to another project (' .. tostring(project_name) .. '); nothing was done'))
  else
    job.timer = vim.fn.timer_start(
      args.timeout_ms,
      function()
        done(
          failure(
            string.format(
              '%s got no answer within %g s; Overleaf may still finish it, so check before repeating, or raise --timeout',
              cmd,
              args.timeout_ms / 1000
            )
          )
        )
      end
    )
    local ok, err = pcall(run, state, args, done)
    if not ok then done(failure(cmd .. ' failed inside overleaf.nvim: ' .. tostring(err))) end
  end
  return id
end

--- Collect a finished command.
---@param id number
---@return table { done = boolean, result = table|nil }
function M.poll(id)
  local job = M._jobs[id]
  if not job then
    return {
      done = true,
      result = failure('The result is no longer available in Neovim; check whether the command took effect'),
    }
  end
  if not job.result then return { done = false } end
  M._jobs[id] = nil
  return { done = true, result = job.result }
end

return M
