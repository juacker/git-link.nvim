local config = require("git-link.config")

local function git_command(args)
	return vim.list_extend({ "git" }, args)
end

local function copy_to_clipboard(url)
	vim.fn.setreg("+", url)
	vim.notify("Git URL copied to clipboard", vim.log.levels.INFO)
end

local function open_url_in_browser(url)
	local opener = ({ Windows = "explorer.exe", OSX = "open", Linux = "xdg-open" })[jit.os]
	if not opener or vim.fn.executable(opener) ~= 1 then
		vim.notify("Could not find a browser opener", vim.log.levels.ERROR)
		return
	end

	local job = vim.fn.jobstart({ opener, url }, {
		detach = true,
		on_exit = function(_, exit_code)
			-- Explorer can return 1 after handing the URL to the default browser.
			if exit_code ~= 0 and not (opener == "explorer.exe" and exit_code == 1) then
				vim.notify(string.format("Browser opener exited with code %d", exit_code), vim.log.levels.WARN)
			end
		end,
	})
	if job <= 0 then
		vim.notify("Could not start the browser opener", vim.log.levels.ERROR)
		return
	end
	vim.notify("Opening git URL in browser", vim.log.levels.INFO)
end

local function remote_ref_prefix(remote)
	return "refs/remotes/" .. remote .. "/"
end

local function remote_refs_containing(git, remote, commits)
	local prefix = remote_ref_prefix(remote)
	local refs, default_ref = {}, nil

	-- Git uses OR for repeated --contains filters. Limit each query's argument size.
	for first = 1, #commits, 128 do
		local args = { "for-each-ref", "--format=%(refname)%09%(objectname)%09%(symref)" }
		for i = first, math.min(first + 127, #commits) do
			table.insert(args, "--contains=" .. commits[i])
		end
		table.insert(args, prefix)
		local output = git(args) or ""
		for ref, oid, target in output:gmatch("([^\t\n]+)\t([^\t\n]+)\t([^\n]*)\n") do
			if ref == prefix .. "HEAD" and target ~= "" then
				default_ref = target
			elseif ref:sub(1, #prefix) == prefix and ref ~= prefix .. "HEAD" then
				refs[ref] = { ref = ref, oid = oid, branch = ref:sub(#prefix + 1) }
			end
		end
	end

	return refs, default_ref
end

local function choose_branch(git, refs, default_ref)
	local first, next_candidate = next(refs)
	if not first or not next(refs, first) then
		return next_candidate
	end

	local upstream = git({ "rev-parse", "--symbolic-full-name", "@{u}" })
	upstream = upstream and upstream:gsub("\n$", "")
	if upstream and refs[upstream] then
		return refs[upstream]
	end
	if default_ref and refs[default_ref] then
		return refs[default_ref]
	end

	local best = first
	for ref in pairs(refs) do
		if ref < best then
			best = ref
		end
	end
	return refs[best]
end

local function nearest_boundaries(git, remote, head)
	local output =
		git({ "rev-list", "--boundary", head, "--not", "--exclude=" .. remote .. "/HEAD", "--remotes=" .. remote })
		or ""
	local boundaries = {}
	for commit in output:gmatch("%-([0-9a-f]+)\n") do
		table.insert(boundaries, commit)
	end
	if #boundaries <= 1 then
		return boundaries
	end

	local closest, min_distance = {}, math.huge
	for _, commit in ipairs(boundaries) do
		local distance = tonumber(git({ "rev-list", "--count", commit .. ".." .. head }))
		if distance and distance < min_distance then
			closest, min_distance = {}, distance
		end
		if distance and distance == min_distance then
			table.insert(closest, commit)
		end
	end
	return closest
end

local function get_branch(git, remote, head)
	local refs, default_ref = remote_refs_containing(git, remote, { head })
	if not next(refs) then
		refs, default_ref = remote_refs_containing(git, remote, nearest_boundaries(git, remote, head))
	end
	return choose_branch(git, refs, default_ref)
end

local function get_permalink(git, remote, head)
	local refs = remote_refs_containing(git, remote, { head })
	if next(refs) then
		return head
	end
	vim.notify(
		string.format("HEAD is not present on remote '%s'. Push or fetch before creating a permalink", remote),
		vim.log.levels.ERROR
	)
end

local function strip_http_userinfo(url)
	return (url:gsub("^([Hh][Tt][Tt][Pp][Ss]?://)([^/?#]+)", function(scheme, authority)
		return scheme .. authority:gsub("^.*@", "")
	end))
end

local function get_remote_url(git, remote, rules)
	local remote_url = git({ "config", "--get", "remote." .. remote .. ".url" })
	if not remote_url or remote_url == "\n" then
		vim.notify(string.format("No remote '%s' found", remote), vim.log.levels.ERROR)
		return
	end
	remote_url = strip_http_userinfo(remote_url:gsub("\n$", ""))

	for _, rule in ipairs(rules) do
		local base_url, matches = remote_url:gsub(rule.pattern, rule.replace)
		if matches > 0 then
			return base_url:gsub("%.git/?$", ""):gsub("/$", ""), rule.format_url
		end
	end
	vim.notify(string.format("No matching URL rule found for remote '%s'", remote), vim.log.levels.ERROR)
end

local function get_selection()
	local buffer = vim.api.nvim_get_current_buf()
	local path = vim.api.nvim_buf_get_name(buffer)
	if path == "" or vim.bo[buffer].buftype ~= "" then
		vim.notify("The current buffer is not a file", vim.log.levels.ERROR)
		return
	end
	local mode = vim.fn.mode()
	local cursor = vim.api.nvim_win_get_cursor(0)[1]
	local anchor = cursor
	if mode == "v" or mode == "V" or mode == "\22" then
		anchor = vim.fn.getpos("v")[2]
	end
	local start_line, end_line = math.min(anchor, cursor), math.max(anchor, cursor)
	return {
		cwd = vim.fn.fnamemodify(path, ":h"),
		filename = vim.fn.fnamemodify(path, ":t"),
		start_line = start_line,
		end_line = end_line,
		lines = vim.api.nvim_buf_get_lines(buffer, 0, end_line, true),
		dos = vim.bo[buffer].fileformat == "dos",
	}
end

local function lines_match(selection, blob)
	local offset = 1
	for _, line in ipairs(selection.lines) do
		if offset > #blob then
			return false
		end
		local newline = blob:find("\n", offset, true)
		local last = newline and newline - 1 or #blob
		if selection.dos and blob:sub(last, last) == "\r" then
			last = last - 1
		end
		if blob:sub(offset, last) ~= line then
			return false
		end
		offset = newline and newline + 1 or #blob + 1
	end
	return true
end

local function get_url(git, selection, permalink, rules)
	local repo = git({ "rev-parse", "--show-prefix", "--verify", "HEAD" })
	if not repo then
		vim.notify("The buffer's directory does not have a Git repository with a commit", vim.log.levels.ERROR)
		return
	end
	local prefix, head = repo:match("^(.*)\n([0-9a-f]+)\n$")
	if not head then
		vim.notify("Could not read the Git repository's HEAD", vim.log.levels.ERROR)
		return
	end
	local path = prefix .. selection.filename
	local tracked = git({ "--literal-pathspecs", "ls-files", "--full-name", "-z", "--", selection.filename })
	if not tracked or tracked:match("^([^%z]+)") ~= path then
		vim.notify(string.format("File '%s' is not tracked by Git", path), vim.log.levels.ERROR)
		return
	end

	local remote = "origin"
	local base_url, format_url = get_remote_url(git, remote, rules)
	if not base_url then
		return
	end

	local ref, oid
	if permalink then
		ref = get_permalink(git, remote, head)
		oid = ref
	else
		local branch = get_branch(git, remote, head)
		if not branch then
			vim.notify("Could not determine a branch on remote 'origin' that shares history with HEAD", vim.log.levels.ERROR)
			return
		end
		ref, oid = branch.branch, branch.oid
	end
	if not oid then
		return
	end

	local blob = git({ "cat-file", "blob", oid .. ":" .. path })
	if not blob then
		vim.notify(string.format("File '%s' does not exist at '%s' on origin", path, ref), vim.log.levels.ERROR)
		return
	end
	if not lines_match(selection, blob) then
		vim.notify("The buffer differs from the linked revision through the selected lines. Line numbers may differ.", vim.log.levels.WARN)
	end

	local url = format_url(base_url, {
		branch = ref,
		ref = ref,
		sha = oid,
		permalink = permalink,
		file_path = path,
		start_line = selection.start_line,
		end_line = selection.end_line,
	})
	return url and strip_http_userinfo(url)
end

local function link(permalink, deliver)
	local selection = get_selection()
	if not selection then
		return
	end
	local rules = config.get_rules()
	local task = coroutine.create(function()
		local url = get_url(coroutine.yield, selection, permalink, rules)
		if url then
			deliver(url)
		end
	end)

	local function step(output)
		local ok, args = coroutine.resume(task, output)
		if not ok then
			vim.notify("Could not generate Git URL", vim.log.levels.ERROR)
		elseif args then
			local stdout
			local started, job = pcall(vim.fn.jobstart, git_command(args), {
				cwd = selection.cwd,
				stdout_buffered = true,
				on_stdout = function(_, lines)
					-- The channel represents stdout NUL bytes as newlines within each list entry.
					for i, line in ipairs(lines) do
						lines[i] = line:gsub("\n", "\0")
					end
					stdout = table.concat(lines, "\n")
				end,
				on_exit = function(_, code)
					step(code == 0 and (stdout or "") or nil)
				end,
			})
			if not started or job <= 0 then
				vim.notify("Could not start Git in the buffer's directory", vim.log.levels.ERROR)
			end
		end
	end
	step()
end

local function git_sync(args)
	local output = vim.fn.system(git_command(args))
	return vim.v.shell_error == 0 and output or nil
end

local function current_head()
	local output = git_sync({ "rev-parse", "--verify", "HEAD" })
	return output and output:gsub("\n$", "")
end

return {
	copy_line_url = function()
		link(false, copy_to_clipboard)
	end,
	open_line_url = function()
		link(false, open_url_in_browser)
	end,
	copy_permalink = function()
		link(true, copy_to_clipboard)
	end,
	open_permalink = function()
		link(true, open_url_in_browser)
	end,
	_private = {
		get_current_branch = function(remote)
			local head = current_head()
			local branch = head and get_branch(git_sync, remote, head)
			return branch and branch.branch
		end,
		get_permalink_ref = function(remote)
			local head = current_head()
			return head and get_permalink(git_sync, remote, head)
		end,
	},
}
