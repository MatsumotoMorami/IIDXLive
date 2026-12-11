local obs = obslua
local ffi = require("ffi")
ffi.cdef[[
int MultiByteToWideChar(unsigned int, unsigned long, const char*, int, wchar_t*, int);
int WideCharToMultiByte(unsigned int, unsigned long, const wchar_t*, int, char*, int, void*, void*);
unsigned long GetPrivateProfileStringW(const wchar_t*, const wchar_t*, const wchar_t*, wchar_t*, unsigned long, const wchar_t*);
unsigned int GetPrivateProfileIntW(const wchar_t*, const wchar_t*, int, const wchar_t*);
unsigned long ExpandEnvironmentStringsW(const wchar_t*, wchar_t*, unsigned long);
int MoveFileExW(const wchar_t*, const wchar_t*, unsigned long);
unsigned long GetLastError(void);
int SHCreateDirectoryExW(void*, const wchar_t*, void*);
]]
local win = ffi.load("kernel32")
local shell = ffi.load("shell32")
local ini, root, events, output, dated
local offset, fragment = 0, ""
local active, pending, current
local moves = {}
local attempted = false

local function wide(text)
    local n = win.MultiByteToWideChar(65001, 8, text, -1, nil, 0)
    if n == 0 then error("Invalid UTF-8 path") end
    local result = ffi.new("wchar_t[?]", n)
    win.MultiByteToWideChar(65001, 8, text, -1, result, n)
    return result
end

local function utf8(text)
    local n = win.WideCharToMultiByte(65001, 0, text, -1, nil, 0, nil, nil)
    if n == 0 then error("Cannot convert Windows path") end
    local result = ffi.new("char[?]", n)
    win.WideCharToMultiByte(65001, 0, text, -1, result, n, nil, nil)
    return ffi.string(result)
end

local function read_ini()
    local file = io.open(ini, "rb")
    if not file then
        obs.script_log(obs.LOG_WARNING, "IIDX Recorder: cannot open " .. ini)
        return false
    end
    file:close()
    local path, value, expanded = wide(ini), ffi.new("wchar_t[32768]"), ffi.new("wchar_t[32768]")
    local section = wide("Recorder")
    if win.GetPrivateProfileIntW(section, wide("Enabled"), 1, path) == 0 or
       win.GetPrivateProfileIntW(wide("Native"), wide("AutoRecord"), 1, path) == 0 then return false end
    win.GetPrivateProfileStringW(section, wide("OutputPath"), wide("recordings"), value, 32768, path)
    local count = win.ExpandEnvironmentStringsW(value, expanded, 32768)
    if count == 0 or count > 32768 then return false end
    output = utf8(expanded):gsub("/", "\\")
    if not output:match("^%a:\\") and output:sub(1, 2) ~= "\\\\" then output = root .. output end
    dated = win.GetPrivateProfileIntW(section, wide("DateFolders"), 0, path) == 1
    return true
end

local function log(level, text)
    obs.script_log(level, "IIDX Recorder: " .. text)
end

local function archive(item)
    local dir = item.directory
    local status = shell.SHCreateDirectoryExW(nil, wide(dir), nil)
    if status ~= 0 and status ~= 183 and status ~= 80 then return false, status end
    for index = 1, 10000 do
        local dest = dir .. "\\" .. item.stem .. (index == 1 and "" or "_" .. index) .. ".mp4"
        if win.MoveFileExW(wide(item.path), wide(dest), 0) ~= 0 then
            log(obs.LOG_INFO, dest)
            return true
        end
        status = tonumber(win.GetLastError())
        if status ~= 80 and status ~= 183 then return false, status end
    end
    return false, 183
end

local function schedule(item, path)
    if not item or not path or not path:lower():match("%.mp4$") then return end
    item.path = path
    item.directory = output .. (dated and "\\" .. item.date or "")
    item.tries = 0
    moves[#moves + 1] = item
end

local function last_path()
    local path = obs.obs_frontend_get_last_recording()
    return path and path ~= "" and path or nil
end

local function follow_recording()
    local path = last_path()
    if not path or path == current then return end
    if pending and pending.path == current then schedule(pending.item, current) end
    current, pending = path, nil
end

local function split(item)
    if not current or pending then return false end
    if obs.obs_frontend_recording_split_file() then
        pending = {path = current, item = item}
        return true
    end
    if not attempted then
        log(obs.LOG_WARNING, "Enable Advanced Output, Hybrid MP4 and Manual Automatic File Splitting.")
        attempted = true
    end
    return false
end

local function process(line)
    if line == "reset" or line == "unsupported" then
        active = nil
        if line == "unsupported" then log(obs.LOG_WARNING, "Game scene layout did not match 010-1027.") end
        return
    end
    local date, stem = line:match("^begin\t(%d%d%d%d%-%d%d%-%d%d)\t([^\t]+)$")
    if date and not stem:find('[<>:"/\\|?*%c]') then
        -- Close the lobby segment. If the previous end still awaits its
        -- keyframe, that cut also supplies the new song's opening boundary.
        if pending or split(nil) then active = {date = date, stem = stem} end
    elseif line == "end" and active then
        if pending and not pending.item then
            log(obs.LOG_WARNING, "Song ended before its opening cut completed. Recording kept under its OBS name.")
        elseif not split(active) then
            log(obs.LOG_WARNING, "Song cut not scheduled. Recording kept under its OBS name.")
        end
        active = nil
    end
end

local function poll()
    for i = #moves, 1, -1 do
        local item = moves[i]
        local ok, err = archive(item)
        item.tries = item.tries + 1
        if ok or err == 17 or item.tries >= 20 then
            if not ok then log(obs.LOG_WARNING, "Could not archive " .. item.path .. " (Win32 " .. tostring(err) .. ").") end
            table.remove(moves, i)
        end
    end
    if not output or not events or not obs.obs_frontend_recording_active() then return end
    follow_recording()
    local file = io.open(events, "rb")
    if not file then return end
    local size = file:seek("end")
    if not size then file:close(); return end
    if size < offset then offset, fragment, active = 0, "", nil end
    file:seek("set", offset)
    local data = fragment .. (file:read(32768) or "")
    offset = file:seek()
    file:close()
    local start = 1
    for finish in data:gmatch("()\n") do
        process(data:sub(start, finish - 1):gsub("\r$", ""))
        start = finish + 1
    end
    fragment = data:sub(start)
end

local function on_event(event)
    if event == obs.OBS_FRONTEND_EVENT_RECORDING_STARTED then
        attempted = false
        active, pending, current, output = nil, nil, last_path(), nil
        if not events or not read_ini() then output = nil; return end
        local file = io.open(events, "rb")
        offset, fragment = file and file:seek("end") or 0, ""
        if file then file:close() end
    elseif event == obs.OBS_FRONTEND_EVENT_RECORDING_STOPPED and output then
        follow_recording()
        if pending and pending.item then schedule(pending.item, pending.path) end
        if active and not pending then schedule(active, current) end
        active, pending, current = nil, nil, nil
    end
end

function script_description()
    return "Use OBS's shared live encoder and archive IIDX songs or courses using IIDXRecorder.ini."
end

function script_defaults(settings)
    obs.obs_data_set_default_string(settings, "recorder_ini", "C:/IIDX/plugins/IIDXRecorder.ini")
end

function script_properties()
    local props = obs.obs_properties_create()
    obs.obs_properties_add_path(props, "recorder_ini", "IIDXRecorder.ini", obs.OBS_PATH_FILE, "INI (*.ini)", nil)
    return props
end

function script_update(settings)
    ini = obs.obs_data_get_string(settings, "recorder_ini"):gsub("/", "\\")
    root = ini:match("^(.*\\)") or ""
    events = root .. "IIDXRecordingEvents.tsv"
end

function script_load(settings)
    script_update(settings)
    obs.obs_frontend_add_event_callback(on_event)
    obs.timer_add(poll, 250)
end

function script_unload()
    obs.timer_remove(poll)
    obs.obs_frontend_remove_event_callback(on_event)
end
