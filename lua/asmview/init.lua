local M = {}

local is_x86 = vim.uv.os_uname().machine:match("x86_64") ~= nil

M.config = {
  opt_level = "2",
  intel = true, -- Intel syntax (x86 only)
  compilers = {
    c = function(src, out, o)
      local cmd = { "gcc", "-S", "-g", "-O" .. o.opt, "-fno-asynchronous-unwind-tables", "-I", o.dir }
      if o.intel then table.insert(cmd, "-masm=intel") end
      vim.list_extend(cmd, { src, "-o", out })
      return cmd
    end,
    cpp = function(src, out, o)
      local cmd = { "g++", "-S", "-g", "-O" .. o.opt, "-fno-asynchronous-unwind-tables", "-I", o.dir }
      if o.intel then table.insert(cmd, "-masm=intel") end
      vim.list_extend(cmd, { src, "-o", out })
      return cmd
    end,
    rust = function(src, out, o)
      local cmd = { "rustc", "--crate-type=lib", "--emit=asm", "-g", "-C", "opt-level=" .. o.opt }
      if o.intel then vim.list_extend(cmd, { "-C", "llvm-args=-x86-asm-syntax=intel" }) end
      vim.list_extend(cmd, { "-o", out, src })
      return cmd
    end,
  },
  demangle = {
    cpp = { "c++filt" },
    rust = { "rustfilt" },
  },
}

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
end

local state = { buf = nil, win = nil }

local function show_output(lines)
  if not (state.buf and vim.api.nvim_buf_is_valid(state.buf)) then
    state.buf = vim.api.nvim_create_buf(false, true)
    vim.bo[state.buf].filetype = "asm"
    vim.bo[state.buf].bufhidden = "hide"
  end
  vim.bo[state.buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
  vim.bo[state.buf].modifiable = false

  if not (state.win and vim.api.nvim_win_is_valid(state.win)) then
    state.win = vim.api.nvim_open_win(state.buf, false, { split = "right", win = 0 })
  else
    vim.api.nvim_win_set_buf(state.win, state.buf)
  end
end

-- Keep only instructions whose .loc points at lines l1..l2 of our source file.
local function filter(asm, src_name, l1, l2, src_lines)
  local files, out, pending = {}, {}, {}
  local cur, last = nil, nil

  for _, line in ipairs(asm) do
    local fnum, rest = line:match("^%s*%.file%s+(%d+)%s+(.*)$")
    local lf, ll = line:match("^%s*%.loc%s+(%d+)%s+(%d+)")

    if fnum then
      if rest:find(src_name, 1, true) then files[fnum] = true end
    elseif lf then
      cur = files[lf] and tonumber(ll) or nil
    elseif line:match("^[%w_.$@]+:") then
      table.insert(pending, line) -- label: keep only if followed by in-range code
    elseif line:match("^%s*%.") or line:match("^%s*[#;@]") or line:match("^%s*//")
        or not line:match("%S") then
      -- directive, comment or blank: skip
    elseif cur and cur >= l1 and cur <= l2 then
      vim.list_extend(out, pending)
      pending = {}
      if cur ~= last then
        table.insert(out, ("; %d: %s"):format(cur, vim.trim(src_lines[cur] or "")))
        last = cur
      end
      table.insert(out, line)
    else
      pending = {}
    end
  end
  return out
end

function M.show(l1, l2)
  local buf = vim.api.nvim_get_current_buf()
  local ft = vim.bo[buf].filetype
  local build = M.config.compilers[ft]
  if not build then
    return vim.notify("asmview: no compiler configured for '" .. ft .. "'", vim.log.levels.WARN)
  end

  local src_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local ext = vim.fn.expand("%:e")
  if ext == "" then ext = ft end

  local tmpdir = vim.fn.tempname()
  vim.fn.mkdir(tmpdir, "p")
  local src_name = "nvim_asm_src." .. ext
  local src, out = tmpdir .. "/" .. src_name, tmpdir .. "/out.s"
  vim.fn.writefile(src_lines, src)

  local cmd = build(src, out, {
    dir = vim.fn.expand("%:p:h"), -- so relative #includes / mod paths still resolve
    opt = M.config.opt_level,
    intel = M.config.intel and is_x86,
  })

  vim.system(cmd, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        vim.fn.delete(tmpdir, "rf")
        local err = vim.split(res.stderr or "", "\n")
        table.insert(err, 1, "; compile failed: " .. table.concat(cmd, " "))
        return show_output(err)
      end

      local lines = filter(vim.fn.readfile(out), src_name, l1, l2, src_lines)
      vim.fn.delete(tmpdir, "rf")

      if #lines == 0 then
        return show_output({
          ("; no code for lines %d-%d"):format(l1, l2),
          "; (optimized away, inlined elsewhere, or never instantiated)",
        })
      end

      local d = M.config.demangle[ft]
      if d and vim.fn.executable(d[1]) == 1 then
        vim.system(d, { stdin = table.concat(lines, "\n"), text = true }, function(r)
          vim.schedule(function()
            show_output(vim.split(r.stdout, "\n", { trimempty = true }))
          end)
        end)
      else
        show_output(lines)
      end
    end)
  end)
end

return M
