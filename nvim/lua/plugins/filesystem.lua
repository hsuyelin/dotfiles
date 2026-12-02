local gh = function(r) return 'https://github.com/' .. r end

local function migrate_project_history()
  local dir = vim.fs.joinpath(vim.fn.stdpath("data"), "project_nvim")
  local legacy = vim.fs.joinpath(dir, "project_history")
  local target = vim.fs.joinpath(dir, "project_history.json")
  if vim.uv.fs_stat(target) or not vim.uv.fs_stat(legacy) then return end

  local projects = {}
  for _, path in ipairs(vim.fn.readfile(legacy)) do
    if path ~= "" then
      projects[#projects + 1] = { path = path, name = vim.fs.basename(path) }
    end
  end
  assert(vim.fn.writefile({ vim.json.encode(projects) }, target) == 0,
    "Failed to migrate project history to " .. target)
end

vim.pack.add({
  {
    src = gh('DrKJeff16/project.nvim'),
    data = { build = migrate_project_history },
  },
})

require("project").setup({
  manual_mode = true,
  patterns = {
    ".git",
    ".project",
    "pubspec.yaml",
  },
  scope_chdir = "global",
})

require("telescope").load_extension("projects")
