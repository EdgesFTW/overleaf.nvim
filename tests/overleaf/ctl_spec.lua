local overleaf = require('overleaf')
local ctl = require('overleaf.ctl')
local config = require('overleaf.config')
local bridge = require('overleaf.bridge')
local project = require('overleaf.project')
local sync = require('overleaf.sync')
local mode = require('overleaf.mode')

describe('overleaf.ctl', function()
  local tmpdir
  local orig_request
  local orig_open_pdf

  before_each(function()
    tmpdir = vim.fn.tempname()
    vim.fn.mkdir(tmpdir, 'p', tonumber('700', 8))
    config.setup({ pdf_dir = tmpdir, sync_dir = tmpdir .. '/sync', cookie = 'overleaf_session2=test' })
    orig_request = bridge.request
    orig_open_pdf = overleaf._open_pdf

    overleaf._state.connected = true
    overleaf._state.project_id = 'proj-1'
    overleaf._state.project_name = 'Prelim'
    overleaf._state.csrf_token = 'csrf-1'
    overleaf._state.root_doc_id = 'doc-main'
    overleaf._state.pdf_path = nil
    overleaf._state.log_path = nil
    overleaf._state.build_id = nil
    overleaf._state.documents = {}
    mode.init('owner', false, 'user-1')
    project._project_tree = {
      { id = 'doc-main', name = 'thesis.tex', path = 'thesis.tex', type = 'doc', parent_id = 'root' },
      { id = 'doc-ch1', name = '1_Intro.tex', path = 'Subsections/1_Intro.tex', type = 'doc', parent_id = 'folder-sub' },
      { id = 'folder-sub', name = 'Subsections', path = 'Subsections/', type = 'folder', parent_id = 'root' },
    }
    sync.start('Prelim')
  end)

  after_each(function()
    ctl.remove_session()
    sync.stop()
    bridge.request = orig_request
    overleaf._open_pdf = orig_open_pdf
    overleaf._state.connected = false
    overleaf._state.project_id = nil
    overleaf._state.project_name = nil
    overleaf._state.root_doc_id = nil
    overleaf._state.pdf_path = nil
    overleaf._state.log_path = nil
    project._project_tree = {}
    vim.fn.delete(tmpdir, 'rf')
  end)

  it('writes and removes private session descriptor', function()
    ctl.write_session(overleaf._state)
    local path = ctl.session_file()
    if vim.v.servername ~= '' then
      local stat = vim.uv.fs_stat(path)
      assert.is_not_nil(stat)
      assert.equals(0, bit.band(stat.mode, tonumber('077', 8)))
      local f = assert(io.open(path, 'r'))
      local data = vim.json.decode(f:read('*a'))
      f:close()
      assert.equals('Prelim', data.project_name)
      assert.equals('proj-1', data.project_id)
      ctl.remove_session()
      assert.is_nil(vim.uv.fs_stat(path))
    end
  end)

  it('parses LaTeX errors and warnings from compile log', function()
    local log = table.concat({
      '(./thesis.tex',
      '(./Subsections/1_Intro.tex',
      '! Undefined control sequence.',
      'l.42 \\badmacro',
      'LaTeX Warning: Reference `fig:missing` on page 3 undefined on input line 55.',
      ')',
      ')',
    }, '\n')
    local summary = ctl.parse_log_summary(log)
    assert.equals(1, #summary.errors)
    assert.equals('./Subsections/1_Intro.tex', summary.errors[1].file)
    assert.equals(42, summary.errors[1].line)
    assert.equals('Undefined control sequence.', summary.errors[1].message)
    assert.equals(1, #summary.warnings)
    assert.equals(55, summary.warnings[1].line)
  end)

  it('lists project tree with is_main flag', function()
    local res = ctl.dispatch('tree')
    assert.is_true(res.ok)
    assert.equals(3, #res.entries)
    local found_main = false
    for _, e in ipairs(res.entries) do
      if e.path == 'thesis.tex' then
        assert.is_true(e.is_main)
        found_main = true
      end
    end
    assert.is_true(found_main)
  end)

  it('compiles, saves compile log, and returns structured diagnostics', function()
    bridge.request = function(method, _, cb)
      assert.equals('compile', method)
      cb(nil, {
        status = 'success',
        buildId = 'build-99',
        clsiServerId = 'clsi-1',
        outputFiles = { { path = 'output.pdf', url = '/project/proj-1/build/build-99/output/output.pdf' } },
        log = '(./thesis.tex\nLaTeX Warning: Citation `foo` undefined on input line 10.\n)',
      })
    end
    overleaf._open_pdf = function(_, _, on_done)
      overleaf._state.pdf_path = tmpdir .. '/overleaf_Prelim.pdf'
      if on_done then on_done(nil) end
    end

    local res = ctl.dispatch('compile', { timeout_ms = 5000 })
    assert.is_true(res.ok)
    assert.equals('success', res.status)
    assert.equals('build-99', res.build_id)
    assert.equals(tmpdir .. '/overleaf_Prelim.pdf', res.pdf_path)
    assert.is_not_nil(res.log_path)
    assert.equals(1, vim.fn.filereadable(res.log_path))
    assert.equals(0, #res.errors)
    assert.equals(1, #res.warnings)
  end)

  it('supports main, rename, and delete over dispatch', function()
    bridge.request = function(method, _, cb)
      if method == 'setRootDoc' or method == 'renameEntity' or method == 'deleteEntity' then
        cb(nil, {})
      else
        cb({ message = 'unexpected method: ' .. method })
      end
    end

    local m0 = ctl.dispatch('main')
    assert.equals('thesis.tex', m0.main)

    local m1 = ctl.dispatch('main', { path = 'Subsections/1_Intro.tex' })
    assert.is_true(m1.ok)
    assert.equals('Subsections/1_Intro.tex', m1.main)

    local r1 = ctl.dispatch('rename', { path = 'Subsections/1_Intro.tex', new_name = '1_Introduction.tex' })
    assert.is_true(r1.ok)
    assert.equals('Subsections/1_Introduction.tex', r1.new_path)

    local d1 = ctl.dispatch('delete', { path = 'Subsections/1_Introduction.tex' })
    assert.is_true(d1.ok)
    assert.equals('Subsections/1_Introduction.tex', d1.deleted)

    local d2 = ctl.dispatch('delete', { path = 'Subsections' })
    assert.is_true(d2.ok)
    assert.equals('folder', d2.type)
  end)
end)
