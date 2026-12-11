local obs = obslua
local ffi = require("ffi")
ffi.cdef[[
int MultiByteToWideChar(unsigned int, unsigned long, const char*, int, wchar_t*, int);
int WideCharToMultiByte(unsigned int, unsigned long, const wchar_t*, int, char*, int, void*, void*);
unsigned long GetPrivateProfileStringW(const wchar_t*, const wchar_t*, const wchar_t*, wchar_t*, unsigned long, const wchar_t*);
unsigned int GetPrivateProfileIntW(const wchar_t*, const wchar_t*, int, const wchar_t*);
unsigned long ExpandEnvironmentStringsW(const wchar_t*, wchar_t*, unsigned long);
int MoveFileExW(const wchar_t*, const wchar_t*, unsigned long);
int DeleteFileW(const wchar_t*);
unsigned long GetLastError(void);
int SHCreateDirectoryExW(void*, const wchar_t*, void*);
]]
local win = ffi.load("kernel32")
local shell = ffi.load("shell32")
local ini, root, events, output, dated
local offset, fragment = 0, ""
local active, pending, current, last_archived
local prev_stopped_path, stale_path
local iidx_session = false
local moves = {}
local cleanups = {}
local attempted = false
local MAX_TRIES = 240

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
            log(obs.LOG_INFO, "Archived " .. item.path .. " -> " .. dest)
            return true
        end
        status = tonumber(win.GetLastError())
        if status ~= 80 and status ~= 183 then return false, status end
    end
    return false, 183
end

local function schedule(item, path)
    if not item or not path or not path:lower():match("%.mp4$") then return end
    for i = #cleanups, 1, -1 do
        if cleanups[i].path == path then table.remove(cleanups, i) end
    end
    for i = 1, #moves do
        if moves[i].path == path then return end
    end
    item.path = path
    item.directory = output .. (dated and "\\" .. item.date or "")
    item.tries = 0
    moves[#moves + 1] = item
end

local function queue_cleanup(path, previous)
    if not path or not path:lower():match("%.mp4$") then return end
    for i = 1, #moves do
        if moves[i].path == path then return end
    end
    for i = 1, #cleanups do
        if cleanups[i].path == path then return end
    end
    cleanups[#cleanups + 1] = {path = path, previous = previous, tries = 0}
end

local function flush_queues()
    for i = #moves, 1, -1 do
        local item = moves[i]
        local ok, err = archive(item)
        item.tries = item.tries + 1
        if ok or err == 2 or err == 3 or err == 17 or item.tries >= MAX_TRIES then
            item.archived = ok
            if not ok then
                log(obs.LOG_WARNING, "Could not archive " .. item.path .. " (Win32 " .. tostring(err) .. ").")
            end
            table.remove(moves, i)
        end
    end
    for i = #cleanups, 1, -1 do
        local item = cleanups[i]
        if item.previous and item.previous.path == item.path then
            table.remove(cleanups, i)
        elseif item.path ~= current and (not item.previous or item.previous.archived ~= nil) then
            local deleted = win.DeleteFileW(wide(item.path)) ~= 0
            local err = deleted and 0 or tonumber(win.GetLastError())
            item.tries = item.tries + 1
            if deleted or err == 2 or err == 3 or item.tries >= MAX_TRIES then
                if deleted then
                    log(obs.LOG_INFO, "Removed temporary segment " .. item.path)
                elseif err ~= 2 and err ~= 3 then
                    log(obs.LOG_WARNING, "Could not remove temporary segment " .. item.path .. " (Win32 " .. tostring(err) .. ").")
                end
                table.remove(cleanups, i)
            end
        end
    end
end

local function last_path()
    local path = obs.obs_frontend_get_last_recording()
    return path and path ~= "" and path or nil
end

local function follow_recording()
    local path = last_path()
    if not path or path == stale_path or path == current then return end
    stale_path = nil
    if pending and pending.path == current then
        if pending.item then
            schedule(pending.item, current)
        elseif pending.discard then
            queue_cleanup(current, pending.previous)
        end
    end
    if pending and pending.item then last_archived = pending.item end
    current, pending = path, nil
end

local function split(item)
    if not current or pending then return false end
    if obs.obs_frontend_recording_split_file() then
        pending = {
            path = current,
            item = item,
            discard = (item == nil),
            previous = last_archived
        }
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
        if line == "reset" then iidx_session = true end
        active = nil
        if line == "unsupported" then
            log(obs.LOG_WARNING, "Game scene layout did not match supported IIDX builds.")
        end
        return
    end
    local date, stem = line:match("^begin\t(%d%d%d%d%-%d%d%-%d%d)\t([^\t]+)$")
    if date and not stem:find('[<>:"/\\|?*%c]') then
        iidx_session = true
        -- Close the lobby/opening segment. If the previous end still awaits its
        -- keyframe, that cut also supplies the new song's opening boundary.
        if pending or split(nil) then
            active = {date = date, stem = stem}
        end
    elseif line == "end" and active then
        iidx_session = true
        if pending and not pending.item then
            pending.discard = false
            log(obs.LOG_WARNING, "Song ended before its opening cut completed. Recording kept under its OBS name.")
        elseif not split(active) then
            log(obs.LOG_WARNING, "Song cut not scheduled. Recording kept under its OBS name.")
        end
        active = nil
    end
end

local function poll()
    if output and events and obs.obs_frontend_recording_active() then
        follow_recording()
        local file = io.open(events, "rb")
        if file then
            local size = file:seek("end")
            if size then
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
            else
                file:close()
            end
        end
    end
    flush_queues()
end

local function on_event(event)
    if event == obs.OBS_FRONTEND_EVENT_RECORDING_STARTED then
        attempted = false
        local initial = last_path()
        if initial and initial == prev_stopped_path then
            current, stale_path = nil, prev_stopped_path
        else
            current, stale_path = initial, nil
        end
        active, pending, last_archived, output = nil, nil, nil, nil
        iidx_session = false
        if not events or not read_ini() then output = nil; return end
        local file = io.open(events, "rb")
        offset, fragment = file and file:seek("end") or 0, ""
        if file then file:close() end
    elseif event == obs.OBS_FRONTEND_EVENT_RECORDING_STOPPED and output then
        follow_recording()
        prev_stopped_path = current or last_path()
        if pending then
            if pending.item then
                schedule(pending.item, pending.path)
                if current and current ~= pending.path and iidx_session then
                    queue_cleanup(current, pending.item)
                end
            elseif pending.discard then
                queue_cleanup(pending.path, pending.previous)
                if not active and current and current ~= pending.path and iidx_session then
                    queue_cleanup(current, pending.previous)
                end
            end
        elseif active and current then
            schedule(active, current)
        elseif iidx_session and current then
            queue_cleanup(current, last_archived)
        end
        active, pending, current, last_archived, stale_path = nil, nil, nil, nil, nil
        iidx_session = false
        flush_queues()
    elseif event == obs.OBS_FRONTEND_EVENT_EXIT then
        flush_queues()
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
    flush_queues()
    obs.timer_remove(poll)
    obs.obs_frontend_remove_event_callback(on_event)
end
