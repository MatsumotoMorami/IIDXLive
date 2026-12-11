local obs = obslua
local log_path = ""
local position = nil
local identity = nil
local fragment = ""
local song = 0
local warned = false
local split_per_song = false
local stage_open = false
local timer_ms = 250
local max_read = 65536

local function follow_tail()
    local file = io.open(log_path, "rb")
    if file then
        identity = file:read("*l")
        position = file:seek("end")
        file:close()
    else
        identity = nil
        position = nil
    end
    fragment = ""
end

local function mark_song()
    song = song + 1
    if not obs.obs_frontend_recording_add_chapter("IIDX " .. song) and not warned then
        warned = true
        obs.script_log(obs.LOG_WARNING, "Cannot add IIDX chapters. Select Hybrid MP4 in OBS recording settings.")
    end
end

local function finish_song()
    if not split_per_song then return end
    local split = obs.obs_frontend_recording_split_file
    if (not split or not split()) and not warned then
        warned = true
        obs.script_log(obs.LOG_WARNING, "Cannot split IIDX recording. Enable Advanced Output > Recording > Automatic File Splitting > Manual.")
    end
end

local function poll()
    if log_path == "" or not obs.obs_frontend_recording_active() then
        return
    end
    local file = io.open(log_path, "rb")
    if not file then
        identity, position, fragment = nil, nil, ""
        stage_open = false
        return
    end
    local first = file:read("*l")
    local size = file:seek("end")
    if not size or size == 0 then
        identity, position, fragment = nil, 0, ""
        stage_open = false
        file:close()
        return
    end
    if not position then
        position, identity = size, first
    elseif size < position or first ~= identity then
        position, identity, fragment = 0, first, ""
        stage_open = false
    end
    if size == position then
        file:close()
        return
    end
    if size - position > max_read then
        -- Do not emit chapters for old lines if OBS was suspended or the log burst.
        file:seek("set", size - max_read)
        file:read("*l")
        position = file:seek()
        fragment = ""
    end
    file:seek("set", position)
    local bytes = file:read(math.min(max_read, size - position)) or ""
    position = file:seek()
    file:close()

    local data = fragment .. bytes
    local start = 1
    local started, finished = false, false
    while true do
        local ending = data:find("\n", start, true)
        if not ending then break end
        local line = data:sub(start, ending - 1)
        if line:find("I:StageInit: Start CStageMain::Init", 1, true) then
            stage_open, started = true, true
        elseif stage_open and line:find("music.reg submit,", 1, true) then
            stage_open, finished = false, true
        end
        start = ending + 1
    end
    fragment = data:sub(start)
    if #fragment > 4096 then fragment = "" end
    -- A chapter's timestamp is current OBS video time, so collapse backlog.
    if started then mark_song() end
    if finished then finish_song() end
end

local function on_event(event)
    if event == obs.OBS_FRONTEND_EVENT_RECORDING_STARTED then
        song, warned, stage_open = 0, false, false
        follow_tail()
    end
end

function script_description()
    return "Adds IIDX chapters to Hybrid MP4 and optionally splits the OBS recording at each logged song settlement."
end

function script_defaults(settings)
    obs.obs_data_set_default_string(settings, "log_path", "C:/IIDX/log.txt")
end

function script_properties()
    local props = obs.obs_properties_create()
    obs.obs_properties_add_path(props, "log_path", "IIDX game log",
        obs.OBS_PATH_FILE, "Log files (*.txt *.log);;All files (*.*)", nil)
    obs.obs_properties_add_bool(props, "split_per_song", "Split file at IIDX song settlement")
    return props
end

function script_update(settings)
    log_path = obs.obs_data_get_string(settings, "log_path")
    split_per_song = obs.obs_data_get_bool(settings, "split_per_song")
    stage_open, warned = false, false
    follow_tail()
end

function script_load(settings)
    script_update(settings)
    obs.obs_frontend_add_event_callback(on_event)
    obs.timer_add(poll, timer_ms)
end

function script_unload()
    obs.timer_remove(poll)
    obs.obs_frontend_remove_event_callback(on_event)
end
