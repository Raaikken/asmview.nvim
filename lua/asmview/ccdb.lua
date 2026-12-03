local M = {}

local cache = {} -- path -> { mtime, entries }
local is_win = vim.fn.has("win32") == 1

local function realpath(p)
  return vim.uv.fs_realpath(p) or vim.fs.normalize(p)
end

local function is_abs(p)
  return p:match("^/") or p:match("^%a:[\\/]")
end

-- Find compile_commands.json in start_dir or any parent (checking common build subdirs).
function M.find(start_dir, subdirs)
  local dirs = { start_dir }
  for p in vim.fs.parents(start_dir) do
    table.insert(dirs, p)
  end
  for _, d in ipairs(dirs) do
    for _, sub in ipairs(subdirs) do
      local f = vim.fs.joinpath(d, sub, "compile_commands.json")
      if vim.uv.fs_stat(f) then return realpath(f) end
    end
  end
end

local function load(path)
  local st = vim.uv.fs_stat(path)
  local c = cache[path]
  if c and c.mtime == st.mtime.sec then return c.entries end
  local ok, data = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
  if not ok or type(data) ~= "table" then return nil, "could not parse " .. path end
  cache[path] = { mtime = st.mtime.sec, entries = data }
  return data
end

-- Split a "command" string the way a POSIX shell would (roughly).
local function shell_split(s)
  local args, cur, quote, has = {}, {}, nil, false
  local i = 1
  while i <= #s do
    local ch = s:sub(i, i)
    if quote == "'" then
      if ch == "'" then quote = nil else table.insert(cur, ch) end
    elseif quote == '"' then
      if ch == "\\" and not is_win and i < #s then
        i = i + 1
        table.insert(cur, s:sub(i, i))
      elseif ch == '"' then
        quote = nil
      else
        table.insert(cur, ch)
      end
    elseif ch == "\\" and not is_win and i < #s then
      i = i + 1
      table.insert(cur, s:sub(i, i))
      has = true
    elseif ch == "'" or ch == '"' then
      quote, has = ch, true
    elseif ch:match("%s") then
      if has then
        table.insert(args, table.concat(cur))
        cur, has = {}, false
      end
    else
      table.insert(cur, ch)
      has = true
    end
    i = i + 1
  end
  if has then table.insert(args, table.concat(cur)) end
  return args
end

-- Returns entry, err, approximate
-- For headers (no entry of their own), borrows flags from a file in the
-- same directory, or failing that the first entry in the database.
function M.entry_for(db_path, file)
  local entries, err = load(db_path)
  if not entries then return nil, err end
  if #entries == 0 then return nil, "compile_commands.json is empty" end

  local target = realpath(file)
  local tdir = vim.fs.dirname(target)
  local same_dir

  for _, e in ipairs(entries) do
    local f = is_abs(e.file) and e.file or vim.fs.joinpath(e.directory, e.file)
    f = realpath(f)
    if f == target then return e, nil, false end
    if not same_dir and vim.fs.dirname(f) == tdir then same_dir = e end
  end
  return same_dir or entries[1], nil, true
end

local skip_with_value = { ["-o"] = true, ["-MF"] = true, ["-MT"] = true, ["-MQ"] = true, ["-MJ"] = true }
local skip = {
  ["-c"] = true, ["-S"] = true, ["-E"] = true,
  ["-M"] = true, ["-MM"] = true, ["-MD"] = true, ["-MMD"] = true, ["-MP"] = true, ["-MG"] = true,
  ["-save-temps"] = true,
}
local wrappers = { ccache = true, sccache = true, distcc = true }
local src_exts = { c = true, cc = true, cpp = true, cxx = true, ["c++"] = true, s = true, S = true }

-- Turn a database entry into a command that emits assembly for `opts.src`.
function M.compile_args(entry, opts)
  local args = vim.list_slice(entry.arguments or shell_split(entry.command))

  while args[1] and wrappers[vim.fs.basename(args[1]):gsub("%.exe$", "")] do
    table.remove(args, 1)
  end

  local cmd = { args[1] }
  local i = 2
  while i <= #args do
    local a = args[i]
    local ext = a:match("%.([%w+]+)$")
    if skip_with_value[a] then
      i = i + 1 -- also skip the value
    elseif skip[a]
      or a:match("^%-o.") or a:match("^%-M[FTQJ].")
      or a:match("^%-flto")
      or (opts.opt and a:match("^%-O"))
      or (not a:match("^%-") and ext and src_exts[ext]) then
      -- drop
    else
      table.insert(cmd, a)
    end
    i = i + 1
  end

  if opts.opt then table.insert(cmd, "-O" .. opts.opt) end
  vim.list_extend(cmd, {
    "-S", "-g", "-fno-lto",
    "-iquote", opts.src_dir, -- so #include "foo.h" still finds siblings
    opts.src, "-o", opts.out,
  })
  return cmd
end

return M
