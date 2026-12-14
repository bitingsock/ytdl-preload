----------------------
-- #example ytdl_preload.conf
-- # make sure lines do not have trailing whitespace
-- # ytdl_opt has no sanity check and should be formatted exactly how it would appear in yt-dlp CLI, they are split into a key/value pair on whitespace
-- # at least on Windows, do not escape '\' in temp, just us a single one for each divider

-- temp=C:\tmp\ytdl
-- keep_faults=no
-- ytdl_opt1=-N 5
-- ytdl_opt2=--sub-langs en.*
-- ytdl_opt#=etc
----------------------
local pathSep = package.config:sub(1, 1)
local platform_is_windows = (pathSep == "\\")
local nextIndex
local caught = true
local ytdl = ""
local utils = require("mp.utils")
local options = require("mp.options")
local opts = {
	temp = platform_is_windows and os.getenv("TEMP") or "/tmp",
	format = mp.get_property("ytdl-format"),
	keep_faults = tostring(mp.get_opt(mp.get_script_name().."_keep_faults") or "false")
}
local toggleFaults = ""
for i = 1,99 do
	opts["ytdl_opt"..i]=""
end
if opts.temp == nil then
	opts.temp = "C:\\temp\\ytdl"
else 
	opts.temp = opts.temp..pathSep.."ytdl"
end

options.read_options(opts, mp.get_script_name())

local additionalOpts = {}
for k, v in pairs(opts) do
	if k:find("ytdl_opt%d+") and v ~= "" then
		additionalOpts[k] = v
	end
end
local cachePath = opts.temp

local restrictFilenames = "--no-windows-filenames"
local chapter_list = {}
local json = {}
local filesToDelete = {}
local AudioDownloadHandle = {}
local VideoDownloadHandle = {}
local JsonDownloadHandle = {}
local skipInitial = false

--from ytdl_hook
local function time_to_secs(time_string)
	local ret
	local a, b, c = time_string:match("(%d+):(%d%d?):(%d%d)")
	if a ~= nil then
		ret = (a * 3600 + b * 60 + c)
	else
		a, b = time_string:match("(%d%d?):(%d%d)")
		if a ~= nil then
			ret = (a * 60 + b)
		end
	end
	return ret
end

local function extract_chapters(data, video_length)
	local ret = {}
	for line in data:gmatch("[^\r\n]+") do
		local time = time_to_secs(line)
		if time and (time < video_length) then
			table.insert(ret, { time = time, title = line })
		end
	end
	table.sort(ret, function(a, b)
		return a.time < b.time
	end)
	return ret
end

local function chapters()
	if json.chapters then
		for i = 1, #json.chapters do
			local chapter = json.chapters[i]
			local title = chapter.title or ""
			if title == "" then
				title = string.format("Chapter %02d", i)
			end
			table.insert(chapter_list, { time = chapter.start_time, title = title })
		end
	elseif not (json.description == nil) and not (json.duration == nil) then
		chapter_list = extract_chapters(json.description, json.duration)
	end
end

local o = {
	exclude = "",
	try_ytdl_first = false,
	use_manifests = false,
	all_formats = false,
	force_all_formats = true,
	ytdl_path = "",
}
local paths_to_search = { "yt-dlp", "yt-dlp_x86" }

options.read_options(o, "ytdl_hook")

local separator = platform_is_windows and ";" or ":"
if o.ytdl_path:match("[^" .. separator .. "]") then
	paths_to_search = {}
	for path in o.ytdl_path:gmatch("[^" .. separator .. "]+") do
		table.insert(paths_to_search, path)
	end
end

local function exec(args)
	local ret = mp.command_native({
		name = "subprocess",
		args = args,
		capture_stdout = true,
		capture_stderr = true,
		playback_only = false
	})
	return ret.status, ret.stdout, ret, ret.killed_by_us
end

local function findYTDLP()
	local msg = require("mp.msg")
	local hookPath = mp.get_property_native("user-data/mpv/ytdl/path")
	if hookPath then
		ytdl = hookPath
		msg.verbose("Found youtube-dl at user-data/mpv/ytdl/path: " .. ytdl)
		return
	end
	local command = {}
	for _, path in pairs(paths_to_search) do
		-- search for youtube-dl in mpv's config dir
		local exesuf = platform_is_windows and not path:lower():match("%.exe$") and ".exe" or ""
		local ytdl_cmd = mp.find_config_file(path .. exesuf)
		if ytdl_cmd then
			msg.verbose("Found youtube-dl at: " .. ytdl_cmd)
			ytdl = ytdl_cmd
			break
		else
			msg.verbose("No youtube-dl found with path " .. path .. exesuf .. " in config directories")
			--search in PATH
			command = {path, "--version"}
			es, json, result, aborted = exec(command)
			if result.error_string == "init" then
				msg.verbose("youtube-dl with path " .. path .. exesuf .. " not found in PATH or not enough permissions")
			else
				msg.verbose("Found youtube-dl with path " .. path .. exesuf .. " in PATH")
				ytdl = path
				break
			end
		end
	end
end
--end ytdl_hook

local title = ""
local destination = ""
local fVideo = ""
local fAudio = ""
local dvID = ""
local waits = 0
local waiter

local function load_files(dtitle, fdestination)
	local audio = ""
	if waits == -1 then
		audio = 'audio-file="' .. fdestination .. '.mka",'
	elseif waits == 8 then
		print("---could not find mka after wait, audio may be missing---")
	end
	waiter:kill()
	waits = 0
	mp.command_native({ name = "loadfile" ,
		url = fdestination .. ".mkv",
		flags = "insert-at",
		index = nextIndex,
		options = audio .. 'force-media-title="' .. dtitle .. '",demuxer-max-back-bytes=1MiB,demuxer-max-bytes=3MiB,ytdl=no,script-opt=ytdl_preload-id=' .. dvID})
	mp.commandv("playlist_remove", nextIndex + 1)
	caught = true
	title = ""
end

local nextFile = ""
local function errorHandler(event)
	local err = false
	if event.prefix == mp.get_script_name() then
		if string.find(event.text, "fragment not found") or string.find(event.text, "Unable to download video") or string.find(event.text, "aria2c exited") or string.find(event.text, "ffmpeg exited") then
			print("error while downloading, reverting to url")
			err = true
		end
		if err == true then
			waiter:kill()
			skipInitial = false
			mp.abort_async_command(AudioDownloadHandle)
			mp.abort_async_command(VideoDownloadHandle)
			mp.command_native({ name = "loadfile" ,
				url = nextFile,
				flags = "insert-at",
				index = nextIndex})
			mp.commandv("playlist_remove", nextIndex + 1)
			mp.unregister_event(errorHandler)
		end
	end
end


waiter = mp.add_periodic_timer(0.25, function ()
	waits = waits + 1
	if utils.file_info(destination .. ".mka") then
		waits = -1
	end
	if waits == -1 or waits == 8 then
		load_files(title, destination)
	end
end, true)

local function listener(event)
	if not caught and event.prefix == mp.get_script_name() and string.find(event.text, "%[download%] Destination: ") and string.find(destination, string.gsub(cachePath, "~/", "")) then

		mp.unregister_event(listener)
		if fAudio == "" then
			load_files(title, destination)
		else
			waiter:resume()
		end
		mp.register_event("log-message", errorHandler)
	end
end

--from ytdl_hook
mp.add_hook("on_preloaded", 10, function()
	if string.find(mp.get_property("path"), cachePath) then
		chapters()
		if next(chapter_list) ~= nil then
			mp.set_property_native("chapter-list", chapter_list)
			mp.set_property_native("user-data/stucker/chapters", chapter_list)
			chapter_list = {}
			json = {}
		end
	end
end)
--end ytdl_hook

local function addOPTS(old, fdrop)
	for i = 1, 99 do
		local opt = mp.get_opt(mp.get_script_name() .. "-ytdl_opt" .. i)
		if opt ~= nil then
			additionalOpts["ytdl_opt" .. i] = opt
		end
	end
	for i = 1, 99 do
		local v = additionalOpts["ytdl_opt" .. i]
		if v and v ~= "" then
			if string.find(v, "%s") then
				for l, w in string.gmatch(v, "([-%w]+) (.+)") do
					if fdrop == false or (fdrop == true and l ~= "-f" and l ~= "--format") then
						table.insert(old, l)
						w = string.gsub(w, '"', '')
						table.insert(old, w)
					end
				end
			else
				table.insert(old, v)
			end
		end
	end
	return old
end

local function download_files(success, result, error)
	if result.killed_by_us then
		print("killed")
		return
	end
	json = utils.parse_json(result.stdout)
	if json and json.requested_downloads and json.requested_downloads[1].filename then
		destination = string.match(json.requested_downloads[1].filename, "(.+)%.[%d%w]+")
		_, title = utils.split_path(destination)
		table.insert(filesToDelete, title)
	end
	if result.stderr ~= "" and result.stderr:find("ERROR") then
		print((result.stderr:gsub("%s+$", "")))
		if result.stderr:find("Unsupported url scheme") then
			return
		end
		local keep = opts.keep_faults
		if toggleFaults ~= "" then
			keep = toggleFaults
		elseif mp.get_opt("ytdl_preload_keep_faults")~=nil then
			keep = tostring(mp.get_opt("ytdl_preload_keep_faults"))
		end
		if keep=="false" then
			print("removing faulty video (entry number: " .. nextIndex + 1 .. ") from playlist")
			mp.commandv("playlist-remove", nextIndex)
		else
			print("keeping faulty video (entry number: " .. nextIndex + 1 .. ") as URL")
		end
		caught = true
		return
	end

	if json._type == "playlist" then
		print("playlist detected. abort preload")
		return
	end
	if json.protocol == "m3u8_native" and json.is_live == true then
		print("live m3u8 detected. abort preload")
		return
	end

	dvID = json.id or ""
	fVideo = json.format_id
	if fVideo:find("+") then
		fAudio = string.match(fVideo, "%+([^/]+)")
		fVideo = string.match(fVideo, "([^/+]+)%+")
		local args = {
			ytdl,
			"--no-continue",
			"-q",
			"-f",
			fAudio,
			restrictFilenames,
			"--no-playlist",
			"--no-part",
			"-o",
			cachePath .. pathSep .. title .. ".mka",
			"--load-info-json",
			json.requested_downloads[1].infojson_filename,
		}
		args = addOPTS(args, true)
		AudioDownloadHandle = mp.command_native_async({
			name = "subprocess",
			args = args,
			playback_only = false,
		}, function() end)
	end

	local args = {
		ytdl,
		-- "-v",
		"--fixup",
		"never",
		"--no-continue",
		"-f",
		fVideo,
		restrictFilenames,
		"--no-playlist",
		"--no-part",
		"-o",
		cachePath .. pathSep .. title .. ".mkv",
		"--load-info-json",
		json.requested_downloads[1].infojson_filename,
	}
	args = addOPTS(args, true)
	VideoDownloadHandle = mp.command_native_async({
		name = "subprocess",
		args = args,
		playback_only = false,
	}, function() end)
	mp.register_event("log-message", listener)
end

local enabled = true
local function DL()
	local enabledOpt = tostring(mp.get_opt("enable_ytdl_preload"))

	if enabled == false then 
		enabledOpt = "false"
	end
	local index = tonumber(mp.get_property("playlist-pos"))
	if tonumber(mp.get_property("playlist-count")) > 1 and index == tonumber(mp.get_property("playlist-count")) - 1 then
		index = -1
	end

	if (enabledOpt and enabledOpt=="false") or
		(tonumber(mp.get_property("playlist-count")) == 1) or
		(not mp.get_property("playlist/" .. index + 1 .. "/filename"):find("://", 0, false))
	then
		return
	end

	nextIndex = index + 1
	nextFile = mp.get_property("playlist/" .. nextIndex .. "/filename")
	if nextFile and caught then
		caught = false
		mp.enable_messages("info")
		if ytdl == "" then
			findYTDLP()
		end
		local args = {
			ytdl,
			"--print-to-file",
			"playlist:%(filename)s",
			cachePath .. pathSep .. "temp.files",
			"--dump-single-json",
			"--write-info-json",
			"--write-subs",
			"--no-simulate",
			"--skip-download",
			restrictFilenames,
			"--no-playlist",
			"--flat-playlist",
			"--no-part",
			"-o",
			cachePath .. pathSep .. "%(title)s.%(ext)s",
			nextFile,
		}
		args = addOPTS(args, false)
		local getFormat=true
		for _,v in pairs(args) do
			if v=="-f" or v=="--format" then
				getFormat=false
			end
		end
		if getFormat and opts.format~=nil and opts.format~="" then
			table.insert(args,"-f")
			table.insert(args,opts.format)
		end
		JsonDownloadHandle = mp.command_native_async({
			name = "subprocess",
			args = args,
			capture_stdout = true,
			capture_stderr = true,
			playback_only = false,
		}, function(...)
			download_files(...)
		end)
	end
end

mp.add_hook("on_unload", 50, function()
	-- mp.abort_async_command(AudioDownloadHandle)
	-- mp.abort_async_command(VideoDownloadHandle)
	mp.abort_async_command(JsonDownloadHandle)
	mp.unregister_event(listener)
	mp.unregister_event(errorHandler)
	caught = true
end)

mp.observe_property("playlist-count", "number", function()
	if skipInitial == true then
		DL()
	else
		skipInitial = true
	end
end)

if platform_is_windows then
	restrictFilenames = "--windows-filenames"
end

mp.register_event("start-file", DL)

local function deletePreload(file)
	if file:find("%.NA%s?$") then
		file = file:gsub("%.NA%s?$","")
		_,file = utils.split_path(file)
	end
	if platform_is_windows then
		for _,v in pairs({"'","’"}) do
			file = file:gsub(v, v..v)
		end
		local ps_command = "Get-ChildItem -LiteralPath " .. cachePath .. " -Filter '" .. file .. ".*' | Remove-Item -Force"
		exec({"powershell.exe",
         "-NoProfile",
         "-NonInteractive",
         "-Command",
         ps_command})
	else
		for _,v in pairs({"'"," "}) do
			file = file:gsub(v, "\\"..v)
		end
		os.execute("rm -f " .. cachePath .. pathSep .. file .. "* &> /dev/null")
	end
end

mp.register_event("shutdown", function()
	mp.abort_async_command(AudioDownloadHandle)
	mp.abort_async_command(VideoDownloadHandle)
	mp.abort_async_command(JsonDownloadHandle)
	local ftd = io.open(cachePath .. "/temp.files", "r")
	if ftd then
		for line in ftd:lines() do
			if line:find("%.NA%s?$") then
				deletePreload(line)
			end
		end
		ftd:close()
	end
	ftd = io.open(cachePath .. "/temp.files", "a")
	if ftd then
		for _, v in pairs(filesToDelete) do
			ftd:write(v .. "\n")
			deletePreload(v)
		end
		ftd:close()
	end
end)

local ftd = io.open(cachePath .. "/temp.files", "r")
if ftd then
	for line in ftd:lines() do
		deletePreload(line)
	end
	ftd:close()
	io.open(cachePath .. "/temp.files", "w"):close()
end

mp.add_key_binding("Y", "toggle_ytdl_preload", function()
	enabled = not enabled
	if enabled == true then
		DL()
	-- else
	-- 	mp.abort_async_command(JsonDownloadHandle)
	-- 	mp.abort_async_command(AudioDownloadHandle)
	-- 	mp.abort_async_command(VideoDownloadHandle)
	end
	mp.osd_message("enable_ytdl_preload="..tostring(enabled))
end)

mp.add_key_binding("Ctrl+f", "toggle_keep_faults", function()
	if toggleFaults == "" then
		toggleFaults = tostring(mp.get_opt(mp.get_script_name().."_keep_faults")) or opts.keep_faults
	end
	if toggleFaults == "true" then
		toggleFaults = "false"
	else
		toggleFaults = "true"
	end
	mp.osd_message("keep_faults="..tostring(toggleFaults))
end)
