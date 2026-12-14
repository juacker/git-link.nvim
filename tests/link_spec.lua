local link = require("git-link")

describe("public link commands", function()
	local temp, repo, initial, copied, opened, messages, jobs
	local original_notify = vim.notify
	local original_setreg = vim.fn.setreg
	local original_jobstart = vim.fn.jobstart
	local original_executable = vim.fn.executable

	local function git(...)
		local command = vim.list_extend({ "git", "-C", repo }, { ... })
		local output = vim.fn.system(command)
		assert.equals(0, vim.v.shell_error, output)
		return vim.trim(output)
	end

	local function edit(path)
		vim.cmd("edit! " .. vim.fn.fnameescape(repo .. "/" .. path))
	end

	local function await(predicate)
		assert.is_true(vim.wait(3000, predicate, 5), vim.inspect(messages))
	end

	local function await_copy()
		await(function()
			return copied ~= nil
		end)
		return copied
	end

	local function select_lines(keys, action)
		vim.keymap.set("x", "Z", action, { buffer = true })
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys .. "Z<Esc>", true, false, true), "mx", false)
	end

	before_each(function()
		temp = vim.fn.tempname()
		repo = temp .. "/repo"
		vim.fn.mkdir(repo .. "/src", "p")
		git("init")
		git("symbolic-ref", "HEAD", "refs/heads/main")
		git("config", "user.name", "Test")
		git("config", "user.email", "test@example.com")
		git("config", "core.quotePath", "true")
		git("config", "core.autocrlf", "false")
		git("remote", "add", "origin", "https://github.com/team/project.git")
		for _, path in ipairs({ "file.lua", "src/café #%.lua", "a[1].lua", "a1.lua" }) do
			vim.fn.writefile({ "one", "two", "three", "four" }, repo .. "/" .. path)
		end
		git("add", "--all")
		git("commit", "-m", "root")
		initial = git("rev-parse", "HEAD")
		git("update-ref", "refs/remotes/origin/main", initial)
		git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")

		copied, opened, messages, jobs = nil, nil, {}, {}
		link.setup()
		vim.fn.setreg = function(register, value)
			assert.equals("+", register)
			copied = value
		end
		vim.notify = function(message, level)
			table.insert(messages, { message, level })
		end
		vim.fn.executable = function()
			return 1
		end
		vim.fn.jobstart = function(cmd, opts)
			if cmd[1] == "git" then
				table.insert(jobs, cmd)
				return original_jobstart(cmd, opts)
			end
			opened = cmd
			return 1
		end
		edit("file.lua")
	end)

	after_each(function()
		vim.notify = original_notify
		vim.fn.setreg = original_setreg
		vim.fn.jobstart = original_jobstart
		vim.fn.executable = original_executable
		vim.cmd("enew!")
		vim.fn.delete(temp, "rf")
	end)

	it("uses the buffer's repository and encodes a nested path", function()
		edit("src/café #%.lua")
		link.copy_line_url()
		assert.equals("https://github.com/team/project/blob/main/src/caf%C3%A9%20%23%25.lua#L1", await_copy())
	end)

	it("treats a filename as a literal Git pathspec", function()
		edit("a[1].lua")
		link.copy_line_url()
		assert.equals("https://github.com/team/project/blob/main/a%5B1%5D.lua#L1", await_copy())
	end)

	it("strips HTTPS credentials and gives the browser a single URL argument", function()
		git("remote", "set-url", "origin", "https://user:fake-secret@github.com/team/project.git")
		edit("src/café #%.lua")
		link.open_line_url()
		await(function()
			return opened ~= nil
		end)
		assert.same({
			({ Linux = "xdg-open", OSX = "open", Windows = "explorer.exe" })[jit.os],
			"https://github.com/team/project/blob/main/src/caf%C3%A9%20%23%25.lua#L1",
		}, opened)
	end)

	it("captures a reversed Visual Block selection before the Git jobs run", function()
		vim.api.nvim_win_set_cursor(0, { 3, 0 })
		select_lines("<C-v>kk", link.copy_permalink)
		edit("a1.lua")
		assert.equals("https://github.com/team/project/blob/" .. initial .. "/file.lua#L1-L3", await_copy())
		assert.same({ { "Git URL copied to clipboard", vim.log.levels.INFO } }, messages)
	end)

	it("refuses a permalink for a staged file missing from HEAD", function()
		vim.fn.writefile({ "new" }, repo .. "/new.lua")
		git("add", "new.lua")
		edit("new.lua")
		link.copy_permalink()
		await(function()
			return #messages > 0
		end)
		assert.is_nil(copied)
		assert.matches("does not exist", messages[1][1])
	end)

	it("refuses a branch link for a file missing from the remote branch", function()
		vim.fn.writefile({ "new" }, repo .. "/new.lua")
		git("add", "new.lua")
		git("commit", "-m", "local only")
		edit("new.lua")
		link.copy_line_url()
		await(function()
			return #messages > 0
		end)
		assert.is_nil(copied)
		assert.matches("does not exist", messages[1][1])

		for _, command in ipairs(jobs) do
			assert.is_false(command[3] == "--count")
		end
	end)

	it("warns when unsaved edits shift the linked line numbers", function()
		vim.api.nvim_buf_set_lines(0, 0, 0, false, { "unsaved" })
		vim.api.nvim_win_set_cursor(0, { 2, 0 })
		link.copy_permalink()
		assert.equals("https://github.com/team/project/blob/" .. initial .. "/file.lua#L2", await_copy())
		assert.equals(vim.log.levels.WARN, messages[1][2])
		assert.matches("Line numbers may differ", messages[1][1])
	end)

	it("formats GitLab ranges for SSH remotes", function()
		git("remote", "set-url", "origin", "git@gitlab.com:team/project.git")
		select_lines("Vjj", link.copy_line_url)
		assert.equals("https://gitlab.com/team/project/-/blob/main/file.lua#L1-3", await_copy())
	end)

	it("uses the remote tip SHA for Bitbucket Cloud branch names with slashes", function()
		git("remote", "set-url", "origin", "https://bitbucket.org/team/project.git")
		git("update-ref", "refs/remotes/origin/feature/example", initial)
		git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/feature/example")
		select_lines("Vj", link.copy_line_url)
		assert.equals("https://bitbucket.org/team/project/src/" .. initial .. "/file.lua#lines-1:2", await_copy())
	end)

	it("chooses the default branch across tied boundaries in one containment query", function()
		local tree = git("rev-parse", "HEAD^{tree}")
		local first = git("commit-tree", tree, "-p", initial, "-m", "first")
		local second = git("commit-tree", tree, "-p", initial, "-m", "second")
		git("update-ref", "refs/remotes/origin/alpha", first)
		git("update-ref", "refs/remotes/origin/zeta", second)
		git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/zeta")
		git("update-ref", "HEAD", git("commit-tree", tree, "-p", first, "-p", second, "-m", "merge"))

		link.copy_line_url()
		assert.equals("https://github.com/team/project/blob/zeta/file.lua#L1", await_copy())
		local containment_calls = 0
		for _, command in ipairs(jobs) do
			if command[2] == "for-each-ref" then
				containment_calls = containment_calls + 1
			end
		end
		assert.equals(2, containment_calls)
	end)
end)
