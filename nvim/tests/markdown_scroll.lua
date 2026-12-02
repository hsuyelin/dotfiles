-- Run with the real configuration: nvim --headless -i NONE -c 'luafile nvim/tests/markdown_scroll.lua'
vim.defer_fn(function()
  local ok, err = xpcall(function()
    local api = vim.api
    local markdown = require('render-markdown')
    local lines = {}
    for i = 1, 175 do lines[i] = 'Line ' .. i end
    for _, row in ipairs({ 142, 145, 148, 151 }) do lines[row] = string.rep('wrapped text ', 20) end
    lines[156] = string.rep('cursor position ', 5)
    for _, row in ipairs({ 157, 158 }) do lines[row] = string.rep('wrapped text ', 13) end
    lines[166] = '```lua'
    for row = 167, 174 do lines[row] = 'print(' .. row .. ')' end
    lines[175] = '```'
    local last = #lines
    vim.o.columns = 122
    vim.o.lines = 48
    vim.cmd('enew!')
    api.nvim_buf_set_lines(0, 0, -1, false, lines)
    vim.bo.filetype = 'markdown'
    vim.wo.wrap = true
    vim.wo.scrolloff = 20
    assert(vim.fn.maparg('<C-d>', 'n') == '' and vim.fn.maparg('<C-u>', 'n') == '', 'Native scrolling keys are remapped')
    api.nvim_win_set_cursor(0, { last - 19, 57 })
    vim.fn.winrestview({ lnum = last - 19, col = 57, curswant = 40, topline = 141 })
    markdown.render({ buf = api.nvim_get_current_buf() })
    vim.wait(500, function() return #api.nvim_buf_get_extmarks(0, -1, 0, -1, {}) > 0 end, 10)
    vim.cmd.redraw()
    local eof_height = api.nvim_win_text_height(0, { start_row = last - 1, end_row = last - 1 }).all
    assert(eof_height > 0, 'Rendered EOF fence has no screen row for native paging')
    assert(#api.nvim_buf_get_extmarks(0, -1, 0, -1, {}) > 0, 'Markdown rendering is inactive')
    for _ = 1, 10 do
      vim.api.nvim_feedkeys(vim.keycode('<C-d>'), 'nx', false)
      vim.cmd.redraw()
      vim.wait(120)
      if vim.fn.line('.') == last then break end
    end
    assert(vim.fn.line('.') == last, 'Ctrl-D stalls before a rendered EOF code fence')
    for _, wrap in ipairs({ true, false }) do
      vim.wo.wrap = wrap
      vim.cmd('normal! gg0')
      for _ = 1, 80 do
        markdown.render({ buf = api.nvim_get_current_buf() })
        vim.wait(120)
        vim.api.nvim_feedkeys(vim.keycode('<C-d>'), 'nx', false)
        vim.cmd.redraw()
        if vim.fn.line('.') == last then break end
      end
      assert(vim.fn.line('.') == last, 'Ctrl-D cannot reach the rendered EOF fence; wrap=' .. tostring(wrap))
      for _ = 1, 80 do
        markdown.render({ buf = api.nvim_get_current_buf() })
        vim.wait(120)
        vim.api.nvim_feedkeys(vim.keycode('<C-u>'), 'nx', false)
        vim.cmd.redraw()
        if vim.fn.line('.') == 1 then break end
      end
      assert(vim.fn.line('.') == 1, 'Ctrl-U cannot reach BOF; wrap=' .. tostring(wrap))
    end
    io.stdout:write('PASS: rendered EOF code fence stays scrollable; native Ctrl-D reaches EOF and Ctrl-U reaches BOF with scrolloff=20, wrap on/off\n')
  end, debug.traceback)
  if not ok then
    io.stderr:write(err .. '\n')
    vim.cmd('cquit')
  end
  vim.cmd('qa!')
end, 400)
