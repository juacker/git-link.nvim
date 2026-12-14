-- Private state
local user_rules = {}

local function encode_path(value)
	return (value:gsub("[^A-Za-z0-9._~/%-]", function(byte)
		return string.format("%%%02X", byte:byte())
	end))
end

local function format_url(base_url, params)
	local host = base_url:match("^https://([^/:]+)")
	host = host and host:lower()
	local ref = encode_path(params.ref or params.branch)
	local path = encode_path(params.file_path)
	local first, last = params.start_line, params.end_line

	if host == "bitbucket.org" then
		-- Bitbucket Cloud's source view requires a SHA for branch names with slashes.
		if ref:find("/", 1, true) and params.sha then
			ref = params.sha
		end
		local anchor = string.format("lines-%d", first)
		if first ~= last then
			anchor = string.format("%s:%d", anchor, last)
		end
		return string.format("%s/src/%s/%s#%s", base_url, ref, path, anchor)
	end

	local gitlab = host == "gitlab.com"
	local route = gitlab and "-/blob" or "blob"
	local url = string.format("%s/%s/%s/%s#L%d", base_url, route, ref, path, first)
	if first == last then
		return url
	end
	return string.format("%s%s%d", url, gitlab and "-" or "-L", last)
end

local default_rules = {
	{
		pattern = "^https?://([^/]+)/(.+)$",
		replace = "https://%1/%2",
		format_url = format_url,
	},
	{
		pattern = "^git@([^:]+):",
		replace = "https://%1/",
		format_url = format_url,
	},
	{
		pattern = "^ssh://git@([^:/]+)/",
		replace = "https://%1/",
		format_url = format_url,
	},
}

local M = {}

function M.setup(opts)
	user_rules = {}

	if opts and opts.url_rules then
		for _, rule in ipairs(opts.url_rules) do
			table.insert(user_rules, rule)
		end
	end
end

function M.get_rules()
	local combined = {}
	for _, rule in ipairs(user_rules) do
		table.insert(combined, rule)
	end
	for _, rule in ipairs(default_rules) do
		table.insert(combined, rule)
	end
	return combined
end

function M.get_default_rule()
	return default_rules[1]
end

--- Internal: Reset user rules (for testing only)
--- @private
function M._reset()
	user_rules = {}
end

return M
