--!nonstrict
local APP = "CalDAV Tasks"

local tasks = {}   -- all tasks from the service
local visible = {} -- open (not completed) tasks shown in the panel
local dav = nil
local MAX_ROWS = 200
local PANEL_HEIGHT = 560 -- keep in sync with the [[panel]] height in plugin.toml
local ROOT_HEIGHT = PANEL_HEIGHT - 16
local CHIPS_PER_ROW = 5 -- quick-date chips per line; lower it if they are clipped
local inputSeed = 0
local pendingComposerValue = nil -- text retained on a failed add, rendered by the next fresh composer
local editingTask = nil -- the task whose editor is expanded
local viewMode = "list" -- "list" | "board"; memory only in this story (Story 1.5 persists)
local localOrder = {} -- href -> position index (AD-4; AD-2 persistence lands here)

-- View-state persistence (AD-2): { version=1, viewMode, order:[hrefs] } — single writer.
local function saveViewState()
	pcall(function()
		local ordered = {}
		local pairs_list = {}
		for href, idx in pairs(localOrder) do table.insert(pairs_list, { href = href, idx = idx }) end
		table.sort(pairs_list, function(a, b) return a.idx < b.idx end)
		for _, e in ipairs(pairs_list) do ordered[#ordered + 1] = e.href end
		local dir = noctalia.pluginDataDir()
		if not dir then return end
		noctalia.writeFile(dir .. "/view-state.json", noctalia.json.encode({ version = 1, viewMode = viewMode, order = ordered }))
	end)
end

local pendingOrder = nil -- order restored once tasks are known (see rebuildVisible)
local function loadViewState()
	pcall(function()
		local dir = noctalia.pluginDataDir()
		if not dir then return end
		local ok, raw = pcall(noctalia.readFile, dir .. "/view-state.json")
		if not (ok and raw and raw ~= "") then return end
		local data = noctalia.json.decode(raw)
		if type(data) ~= "table" or data.version ~= 1 then return end -- reject foreign/corrupt schema
		if data.viewMode == "board" or data.viewMode == "list" then viewMode = data.viewMode end
		if type(data.order) == "table" then
			pendingOrder = {}
			for _, href in ipairs(data.order) do
				if type(href) == "string" and href ~= "" then pendingOrder[#pendingOrder + 1] = href end
			end
		end
	end)
end
local boardFlat = {} -- cards in flat lane order, rebuilt each board render (onKey uses it)
local selectedHref = nil -- keyboard selection: single href (AD-5, memory only)
local hoveredHref = nil -- pointer-hovered item (board card / list row); retracts on leave and panel close
local pinnedDescription = nil -- href of the board card whose description line is pinned (D key)
local composerFocusPending = false -- set before a render that must grab composer focus once
local tagQuery = ""     -- current text in the tag filter input
local tagSeed = 0       -- bumped to re-create (clear) the tag input
local dueSeed = 0       -- bumped to re-create the due-date input
local titleSeed = 0     -- bumped to re-create the title input
local dueDraft = nil    -- {href, text}: due-date text typed but not yet submitted
local titleDraft = nil  -- {href, text}: title text typed but not yet submitted
local dismissedDone = {}   -- hrefs of done rows hidden by clear-done (memory only)
local doneRows = {}       -- currently shown done tasks (server state), dimmed, at the end


local render -- forward declaration

local function requestRefresh()
	noctalia.state.set("refreshRequest", (noctalia.state.get("refreshRequest") or 0) + 1)
end

local function report(where, err)
	local msg = "[" .. where .. "] " .. tostring(err)
	noctalia.log(msg)
	noctalia.notifyError(APP, msg)
end

local function auth()
	return noctalia.getConfig("username") or "", noctalia.getConfig("password") or ""
end

-- Credentials are only ever sent to the configured server (fetch_tasks.py
-- enforces the same rule for its own requests).
local function originOf(url)
	local scheme, host = tostring(url or ""):match("^(%a[%w+.-]*)://([^/]+)")
	if not scheme then return nil end
	return scheme:lower() .. "://" .. host:lower()
end

local function isConfiguredServer(url)
	local want = originOf(noctalia.getConfig("server"))
	return want ~= nil and originOf(url) == want
end

-- ===== iCalendar helpers (plain string work, no host API) =====

local function eolOf(ics)
	return ics:find("\r\n", 1, true) and "\r\n" or "\n"
end

local function splitLines(ics)
	local text = ics:gsub("\r\n", "\n")
	local lines, pos = {}, 1
	while pos <= #text do
		local nl = text:find("\n", pos, true)
		if nl then
			lines[#lines + 1] = text:sub(pos, nl - 1)
			pos = nl + 1
		else
			lines[#lines + 1] = text:sub(pos)
			break
		end
	end
	return lines
end

local function isContinuation(line)
	local c = line:sub(1, 1)
	return c == " " or c == "\t"
end

local function propName(line)
	return (line:match("^([%w%-]+)[;:]") or ""):upper()
end

-- Escape a TEXT value (RFC 5545 3.3.11).
local function escapeText(s)
	s = s:gsub("\\", "\\\\")
	s = s:gsub(";", "\\;")
	s = s:gsub(",", "\\,")
	s = s:gsub("\r?\n", "\\n")
	return s
end

-- First top-level property line called `name` in the first VTODO, or nil.
local function readProp(ics, name)
	local inTodo, sub = false, 0
	for _, line in ipairs(splitLines(ics)) do
		if not isContinuation(line) then
			local upper = line:upper()
			if not inTodo then
				if upper == "BEGIN:VTODO" then inTodo = true end
			elseif upper:sub(1, 6) == "BEGIN:" then
				sub = sub + 1
			elseif upper:sub(1, 4) == "END:" then
				if sub == 0 then return nil end
				sub = sub - 1
			elseif sub == 0 and propName(line) == name then
				return line
			end
		end
	end
	return nil
end

-- Edit the top-level properties of the first VTODO: every property named in
-- `drop` (a set of upper-case names) is removed together with its folded
-- continuation lines, and the lines in `add` are inserted after BEGIN:VTODO.
-- Properties inside sub-components such as VALARM are never touched, and the
-- file's own line ending is kept.
local function editVtodo(ics, drop, add)
	local eol = eolOf(ics)
	local out = {}
	local inTodo, done, sub, skipping = false, false, 0, false
	for _, line in ipairs(splitLines(ics)) do
		local keep = true
		if isContinuation(line) then
			keep = not skipping
		else
			skipping = false
			local upper = line:upper()
			if not inTodo then
				if not done and upper == "BEGIN:VTODO" then
					inTodo = true
					out[#out + 1] = line
					for _, a in ipairs(add) do out[#out + 1] = a end
					keep = false
				end
			elseif upper:sub(1, 6) == "BEGIN:" then
				sub = sub + 1
			elseif upper:sub(1, 4) == "END:" then
				if sub == 0 then
					inTodo, done = false, true
				else
					sub = sub - 1
				end
			elseif sub == 0 and drop[propName(line)] then
				skipping = true
				keep = false
			end
		end
		if keep then out[#out + 1] = line end
	end
	return table.concat(out, eol) .. eol
end

-- Every edit also refreshes LAST-MODIFIED and DTSTAMP, as other clients do.
local function edit(ics, dropNames, addLines)
	local drop = { ["LAST-MODIFIED"] = true, ["DTSTAMP"] = true }
	for _, n in ipairs(dropNames) do drop[n] = true end
	local stamp = os.date("!%Y%m%dT%H%M%SZ")
	local add = { "LAST-MODIFIED:" .. stamp, "DTSTAMP:" .. stamp }
	for _, l in ipairs(addLines) do add[#add + 1] = l end
	return editVtodo(ics, drop, add)
end

local function setDone(ics)
	local stamp = os.date("!%Y%m%dT%H%M%SZ")
	return edit(ics, { "STATUS", "PERCENT-COMPLETION", "COMPLETED" }, {
		"STATUS:COMPLETED", "PERCENT-COMPLETION:100", "COMPLETED:" .. stamp,
	})
end

-- Start/stop in-progress on the server.
local function setInProgress(ics)
	return edit(ics, { "STATUS" }, { "STATUS:IN-PROCESS" })
end

local function setNotInProgress(ics)
	return edit(ics, { "STATUS" }, { "STATUS:NEEDS-ACTION" })
end

-- Replace the task's categories (all CATEGORIES lines) with `tags`.
local function setCategories(ics, tags)
	local add = {}
	if #tags > 0 then
		local escaped = {}
		for i, tag in ipairs(tags) do escaped[i] = escapeText(tag) end
		add[1] = "CATEGORIES:" .. table.concat(escaped, ",")
	end
	return edit(ics, { "CATEGORIES" }, add)
end

-- DUE must have the same value type as DTSTART (DATE vs DATE-TIME), so the new
-- line follows the task's DTSTART when it has one.
local function dueLineFor(ics, ymd)
	local ds = readProp(ics, "DTSTART")
	if not ds then return "DUE;VALUE=DATE:" .. ymd end
	local value = ds:match("^[^:]*:(.*)$") or ""
	if not value:find("T", 1, true) then return "DUE;VALUE=DATE:" .. ymd end
	if value:sub(-1) == "Z" then return "DUE:" .. ymd .. "T000000Z" end
	local tzid = ds:match(";TZID=([^:;]+)")
	if tzid then return "DUE;TZID=" .. tzid .. ":" .. ymd .. "T000000" end
	return "DUE:" .. ymd .. "T000000"
end

-- Set (or clear) the DUE line. dateStr is "YYYY-MM-DD" or nil.
local function setDue(ics, dateStr)
	local add = {}
	if dateStr then
		add[1] = dueLineFor(ics, (dateStr:gsub("-", "")))
	end
	-- a task cannot have both DUE and DURATION
	return edit(ics, { "DUE", "DURATION" }, add)
end

-- Replace the task's title.
local function setSummary(ics, text)
	return edit(ics, { "SUMMARY" }, { "SUMMARY:" .. escapeText(text) })
end

-- ===== end of iCalendar helpers =====

local function setOrder(newHrefs)
	localOrder = {}
	for i, href in ipairs(newHrefs) do localOrder[tostring(href)] = i end
	saveViewState()
end

local function pruneOrder()
	local live = {}
	for _, t in ipairs(tasks or {}) do live[tostring(t.href)] = true end
	for href in pairs(localOrder) do if not live[href] then localOrder[href] = nil end end
end

-- Sort open tasks by the order map; unmapped hrefs keep their original relative order (appended at end).
local function applyOrder(vis)
	local indexed, unmapped = {}, {}
	for i, t in ipairs(vis) do
		local idx = localOrder[tostring(t.href)]
		if idx then indexed[#indexed + 1] = { t = t, idx = idx } else unmapped[#unmapped + 1] = { t = t, orig = i } end
	end
	table.sort(indexed, function(a, b) return a.idx < b.idx end)
	table.sort(unmapped, function(a, b) return a.orig < b.orig end)
	local out = {}
	for _, e in ipairs(indexed) do out[#out + 1] = e.t end
	for _, e in ipairs(unmapped) do out[#out + 1] = e.t end
	return out
end

local function rebuildVisible()
	if pendingOrder then
		-- restore deferred order once tasks are known: drop unknown hrefs, renumber, rewrite file (AD-2)
		local live = {}
		for _, t in ipairs(tasks or {}) do live[tostring(t.href)] = true end
		local restored = {}
		for _, href in ipairs(pendingOrder) do
			if live[href] then restored[#restored + 1] = href end
		end
		pendingOrder = nil
		localOrder = {}
		for i, href in ipairs(restored) do localOrder[href] = i end
		saveViewState()
	end
	pruneOrder()
	visible = {}
	doneRows = {}
	for _, t in ipairs(tasks) do
		if t.done then
			if not dismissedDone[tostring(t.href)] then doneRows[#doneRows + 1] = t end
		else
			visible[#visible + 1] = t
		end
	end
	visible = applyOrder(visible)
	-- forget dismissals for tasks that are open again (e.g. reopened via status cycle)
	for href in pairs(dismissedDone) do
		local still = false
		for _, t in ipairs(tasks) do
			if tostring(t.href) == href and t.done then still = true break end
		end
		if not still then dismissedDone[href] = nil end
	end
end

local function taskHasTag(t, tag)
	for _, x in ipairs(t.tags or {}) do
		if x == tag then return true end
	end
	return false
end

-- Tags used anywhere in the calendar (sorted, deduplicated).
local function collectAllTags()
	local seen = {}
	local out = {}
	for _, t in ipairs(tasks) do
		for _, tag in ipairs(t.tags or {}) do
			if not seen[tag] then
				seen[tag] = true
				out[#out + 1] = tag
			end
		end
	end
	table.sort(out)
	return out
end

-- Change one task on the server: GET the live VTODO, apply `transform`, PUT it
-- back. The PUT carries If-Match with the ETag from the last sync, so a change
-- made elsewhere in between is rejected (HTTP 412) instead of overwritten.
-- The service does not know the new ETag after our own write, so it is
-- dropped until the next sync supplies it.
local function updateTask(t, label, transform, onFail)
	if t.creating then
		noctalia.notify(APP, label .. ": the task is still being created — try again in a moment")
		requestRefresh()
		return
	end
	if not isConfiguredServer(t.href) then
		noctalia.notify(APP, label .. ": refusing to send credentials to a different server")
		if onFail then onFail() end
		return
	end
	local u, p = auth()
	local function failed()
		if onFail then onFail() end
	end
	noctalia.http({
		url = t.href,
		method = "GET",
		basic_username = u,
		basic_password = p,
	}, function(resp)
		local ok, err = pcall(function()
			local status = resp and resp.status
			if status == 404 then
				noctalia.notify(APP, label .. ": this task no longer exists on the server")
				failed()
				requestRefresh()
				return
			end
			if not (resp and resp.ok and status == 200) then
				noctalia.notify(APP, label .. ": could not read the task (HTTP " .. tostring(status) .. ")")
				failed()
				requestRefresh()
				return
			end
			local ics = resp.body or ""
			if not ics:find("BEGIN:VTODO", 1, true) then
				noctalia.notify(APP, label .. ": the server did not return a task")
				failed()
				requestRefresh()
				return
			end
			local headers = { "Content-Type: text/calendar; charset=utf-8" }
			if t.etag and not t.etag:find("^W/") then
				headers[#headers + 1] = "If-Match: " .. t.etag
			end
			noctalia.http({
				url = t.href,
				method = "PUT",
				body = transform(ics),
				headers = headers,
				basic_username = u,
				basic_password = p,
			}, function(putResp)
				local s = putResp and putResp.status
				if putResp and putResp.ok and (s == 200 or s == 201 or s == 204) then
					t.etag = nil
				elseif s == 412 then
					noctalia.notify(APP, label .. ": the task was changed elsewhere — refreshed, please try again")
					failed()
				else
					noctalia.notify(APP, label .. " failed: HTTP " .. tostring(s))
					failed()
				end
				requestRefresh()
			end)
		end)
		if not ok then
			report(label, err)
			failed()
			requestRefresh()
		end
	end)
end

-- Optimistically update + persist a task's tag list.
local function saveTaskTags(t, newTags)
	t.tags = newTags
	render()
	updateTask(t, "Tag save", function(ics) return setCategories(ics, newTags) end)
end

-- Optimistically update + persist a task's due date. dateStr "YYYY-MM-DD" or nil.
local function saveTaskDue(t, dateStr, onFail)
	t.due = dateStr and dateStr:gsub("-", "") or nil
	render()
	updateTask(t, "Due date save", function(ics) return setDue(ics, dateStr) end, onFail)
end

-- Optimistically update + persist a task's title.
local function saveTaskTitle(t, text, onFail)
	t.summary = text
	render()
	updateTask(t, "Rename", function(ics) return setSummary(ics, text) end, onFail)
end

-- Title and due date in a single write (two writes would race on the same ETag).
local function saveTaskTitleAndDue(t, text, dateStr, onFail)
	t.summary = text
	t.due = dateStr and dateStr:gsub("-", "") or nil
	render()
	updateTask(t, "Save", function(ics) return setDue(setSummary(ics, text), dateStr) end, onFail)
end

local function addTagTo(t, tag)
	if taskHasTag(t, tag) then return end
	local new = {}
	for _, x in ipairs(t.tags or {}) do new[#new + 1] = x end
	new[#new + 1] = tag
	saveTaskTags(t, new)
end

local function removeTagFrom(t, tag)
	local new = {}
	for _, x in ipairs(t.tags or {}) do
		if x ~= tag then new[#new + 1] = x end
	end
	if #new == #(t.tags or {}) then return end
	saveTaskTags(t, new)
end

-- Complete a task: it moves to the end of the list, dimmed, until its time is up.
local function completeTask(t)
	if not t or t.done then return end

	t.done = true
	editingTask = nil
	tagQuery = ""
	rebuildVisible()
	render()

	updateTask(t, "Complete", setDone, function()
		-- the write failed: it is not completed after all
		t.done = false
		rebuildVisible()
		render()
	end)
end


-- [dates:begin]
-- Dates. A day number (days since 1970-01-01) turns date arithmetic into plain
-- integer maths. Only todayNum() reads the clock, so everything else can be
-- tested with a fixed "today".

local function monthLength(y, m)
	local days = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
	if m == 2 and ((y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0) then return 29 end
	return days[m]
end

-- A real calendar date (the old range checks accepted 2026-02-31).
local function isRealDate(y, m, d)
	if m < 1 or m > 12 or d < 1 then return false end
	return d <= monthLength(y, m)
end

local function daysFromCivil(y, m, d)
	if m <= 2 then y = y - 1 end
	local era = math.floor(y / 400)
	local yoe = y - era * 400
	local mp = (m > 2) and (m - 3) or (m + 9)
	local doy = math.floor((153 * mp + 2) / 5) + d - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	return era * 146097 + doe - 719468
end

local function civilFromDays(z)
	z = z + 719468
	local era = math.floor(z / 146097)
	local doe = z - era * 146097
	local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524)
		- math.floor(doe / 146096)) / 365)
	local y = yoe + era * 400
	local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
	local mp = math.floor((5 * doy + 2) / 153)
	local d = doy - math.floor((153 * mp + 2) / 5) + 1
	local m = (mp < 10) and (mp + 3) or (mp - 9)
	if m <= 2 then y = y + 1 end
	return y, m, d
end

local function ymdOf(n)
	local y, m, d = civilFromDays(n)
	return ("%04d-%02d-%02d"):format(y, m, d)
end

local function todayNum()
	local t = os.date("*t")
	return daysFromCivil(t.year, t.month, t.day)
end

-- Monday = 0 … Sunday = 6
local function weekdayOf(n) return (n + 3) % 7 end

-- The Friday that ends the current working week. On Saturday and Sunday the
-- current week is the one that starts on Monday.
local function endOfWeek(n)
	local wd = weekdayOf(n)
	return n + (wd <= 4 and (4 - wd) or (11 - wd))
end

local function endOfMonth(n)
	local y, m = civilFromDays(n)
	return daysFromCivil(y, m, monthLength(y, m))
end

-- Quick-pick dates for the editor. A chip whose date is the same as an earlier
-- one is left out (on a Thursday, "This week" would just repeat "Tomorrow").
local function dueChips(today)
	local candidates = {
		{ "Today", today },
		{ "Tomorrow", today + 1 },
		{ "This week", endOfWeek(today) },
		{ "Next week", endOfWeek(today) + 7 },
		{ "Month", endOfMonth(today) },
	}
	local out, used = {}, {}
	for _, c in ipairs(candidates) do
		if not used[c[2]] then
			used[c[2]] = true
			out[#out + 1] = { label = c[1], ymd = ymdOf(c[2]) }
		end
	end
	return out
end

local WEEKDAYS = {
	mon = 0, monday = 0, tue = 1, tues = 1, tuesday = 1, wed = 2, weds = 2, wednesday = 2,
	thu = 3, thur = 3, thurs = 3, thursday = 3, fri = 4, friday = 4,
	sat = 5, saturday = 5, sun = 6, sunday = 6,
}

-- Read a due-date text. Returns ok, "YYYY-MM-DD" (nil date with ok = clear the date).
-- Accepted: 2026-10-31 · today, tomorrow · mon … sun (the next one) · +3, 3d, 2w ·
-- 31.10, 31/10 (day first, the next time that date comes round) · 31.10.2026, 31.10.26
local function parseDueText(text, today)
	local s = (text or ""):lower():match("^%s*(.-)%s*$")
	if s == "" then return true, nil end

	local y, m, d = s:match("^(%d%d%d%d)%-(%d%d?)%-(%d%d?)$")
	if y then
		if isRealDate(tonumber(y), tonumber(m), tonumber(d)) then
			return true, ymdOf(daysFromCivil(tonumber(y), tonumber(m), tonumber(d)))
		end
		return false, nil
	end

	if s == "today" then return true, ymdOf(today) end
	if s == "tomorrow" or s == "tom" then return true, ymdOf(today + 1) end

	local wd = WEEKDAYS[s]
	if wd then
		local delta = (wd - weekdayOf(today)) % 7
		if delta == 0 then delta = 7 end
		return true, ymdOf(today + delta)
	end

	local n, unit = s:match("^%+(%d+)([dw]?)$")
	if not n then n, unit = s:match("^(%d+)([dw])$") end
	if n then
		n = tonumber(n) * (unit == "w" and 7 or 1)
		if n > 3650 then return false, nil end
		return true, ymdOf(today + n)
	end

	s = s:gsub("[./%-]+$", "") -- "10.11." -> "10.11"
	local a, b, c = s:match("^(%d+)[./%-](%d+)[./%-](%d+)$")
	if a then
		local yy, mm, dd
		if #a == 4 then
			yy, mm, dd = a, b, c
		else
			dd, mm, yy = a, b, c
			if #yy == 2 then yy = "20" .. yy end
		end
		if #yy == 4 and #mm <= 2 and #dd <= 2
			and isRealDate(tonumber(yy), tonumber(mm), tonumber(dd)) then
			return true, ymdOf(daysFromCivil(tonumber(yy), tonumber(mm), tonumber(dd)))
		end
		return false, nil
	end

	a, b = s:match("^(%d+)[./%-](%d+)$")
	if a and #a <= 2 and #b <= 2 then
		local dd, mm = tonumber(a), tonumber(b)
		local thisYear = civilFromDays(today)
		for yy = thisYear, thisYear + 8 do -- 29.2 may be a few years away
			if isRealDate(yy, mm, dd) then
				local n2 = daysFromCivil(yy, mm, dd)
				if n2 >= today then return true, ymdOf(n2) end
			end
		end
	end
	return false, nil
end

-- "Pay invoice !fri" -> "Pay invoice", "2026-10-16". Only a last word that starts
-- with "!" and reads as a date is taken; anything else stays part of the title.
local function splitDueSuffix(text, today)
	local title, token = text:match("^(.-)%s+!(%S+)$")
	if title and title ~= "" then
		local ok, ymd = parseDueText(token, today)
		if ok and ymd then return title, ymd end
	end
	return text, nil
end
-- [dates:end]

-- Add a task: show it at once, PUT a new VTODO to a UID-derived URL, and let
-- the next sync replace the temporary entry with the server's copy.
local function addTask(value, onFail)
	local text = ((value or ""):match("^%s*(.-)%s*$"))
	if text == "" then return end
	local dueYmd
	text, dueYmd = splitDueSuffix(text, todayNum())
	local dueDigits = dueYmd and (dueYmd:gsub("-", "")) or nil
	local calUrl = dav and dav.calUrl
	if not calUrl then
		noctalia.notify(APP, "Calendar URL not known yet — try again in a moment")
		if onFail then onFail() end
		return
	end
	if not isConfiguredServer(calUrl) then
		noctalia.notify(APP, "Calendar URL is on a different server — not sending credentials")
		if onFail then onFail() end
		return
	end
	local u, p = auth()
	local stamp = os.date("!%Y%m%dT%H%M%SZ")
	local uid = ("%s-%d-%d"):format(stamp, os.time(), math.random(1000000))
	local body = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//CalDAV Tasks Sync (Noctalia)//EN\r\n"
		.. "BEGIN:VTODO\r\nUID:" .. uid .. "\r\nCREATED:" .. stamp .. "\r\n"
		.. "LAST-MODIFIED:" .. stamp .. "\r\nDTSTAMP:" .. stamp .. "\r\n"
		.. "SUMMARY:" .. escapeText(text) .. "\r\nSTATUS:NEEDS-ACTION\r\n"
		.. (dueDigits and ("DUE;VALUE=DATE:" .. dueDigits .. "\r\n") or "")
		.. "END:VTODO\r\nEND:VCALENDAR\r\n"
	local href = calUrl .. uid .. ".ics"

	-- Temporary entry, shown at the top. `creating` blocks edits until the PUT
	-- has finished. A new list is built so the shared one is not modified.
	local newTask = {
		href = href, etag = nil, summary = text,
		done = false, tags = {}, due = dueDigits, creating = true,
	}
	local minIdx = math.huge
	for _, v in pairs(localOrder) do if v < minIdx then minIdx = v end end
	localOrder[tostring(href)] = (minIdx == math.huge and 1 or (minIdx - 1)) -- pin the creating entry to the top (memory only; disk rewrite happens on success/failure paths below)
	local updated = { newTask }
	for _, x in ipairs(tasks) do updated[#updated + 1] = x end
	tasks = updated
	rebuildVisible()
	render()

	noctalia.http({
		url = href,
		method = "PUT",
		body = body,
		-- never overwrite an existing resource
		headers = { "Content-Type: text/calendar; charset=utf-8", "If-None-Match: *" },
		basic_username = u,
		basic_password = p,
	}, function(resp)
		newTask.creating = false
		if not (resp and resp.ok and (resp.status == 200 or resp.status == 201 or resp.status == 204)) then
			-- take the temporary entry back out first, so no phantom row flashes
			local kept = {}
			for _, x in ipairs(tasks) do
				if x ~= newTask then kept[#kept + 1] = x end
			end
			tasks = kept
			rebuildVisible()
			saveViewState() -- drop the temp href from the file too (AD-2)
			noctalia.notify(APP, "Add failed: HTTP " .. tostring(resp and resp.status))
			if onFail then onFail() end -- recreates the composer with the draft (single render inside)
		end
		requestRefresh()
	end)
end

-- Tag capsule; optionally clickable.
local function tagChip(tag, onClick)
	local props = {
		fill = "on_surface/0.08",
		radius = 999,
		paddingH = 8,
		paddingV = 3,
		align = "center",
	}
	if onClick then props.onClick = onClick end
	return ui.row(props, {
		ui.label({ text = tostring(tag), fontSize = 10, color = "on_surface/0.7" }),
	})
end

-- Due-date capsule (mirrors tagChip; overdue gets the primary accent + "!" marker).
local function dueChip(text, overdue)
	return ui.row({
		fill = "on_surface/0.08",
		radius = 999,
		paddingH = 8,
		paddingV = 3,
		align = "center",
	}, {
		ui.glyph({ name = "calendar", size = 10, color = overdue and "primary" or "on_surface/0.6" }),
		ui.label({ text = (overdue and "! " or "") .. tostring(text), fontSize = 9, color = overdue and "primary" or "on_surface/0.7" }),
	})
end

local MONTHS = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }

local function dueInfo(raw)
	if type(raw) ~= "string" then return nil, false end
	local y, m, d = raw:match("^(%d%d%d%d)(%d%d)(%d%d)")
	local yi, mi, di = tonumber(y), tonumber(m), tonumber(d)
	if not (yi and mi and di and mi >= 1 and mi <= 12 and di >= 1 and di <= 31) then
		return nil, false
	end
	local now = os.date("*t")
	local todayNum = now.year * 10000 + now.month * 100 + now.day
	local num = yi * 10000 + mi * 100 + di
	local text = tostring(di) .. " " .. (MONTHS[mi] or "?")
	if yi ~= now.year then
		text = text .. " '" .. tostring(yi):sub(3)
	end
	return text, (num < todayNum)
end

-- Board lanes: derived from server task status at render time (AD-3) — no server writes.
-- READY = open and not in progress; IN_PROGRESS = STATUS:IN-PROCESS; DONE = done.
local function boardLaneOf(t)
	if t.done then return "done" end
	if tostring(t.status or "") == "IN-PROCESS" then return "in_progress" end
	return "ready"
end

local LANE_ORDER = { "ready", "in_progress", "done" }
local LANE_LABELS = { ready = "READY", in_progress = "IN_PROGRESS", done = "DONE" }
-- Lane status tokens (Story 2.1 gate mapping — see plan Implementation Notes).
local LANE_TOKENS = { ready = "on_surface/0.6", in_progress = "primary", done = "tertiary" }

-- Read a due-date text; tells the user and returns false if it is not a date.
local function parseDue(text)
	local ok, ymd = parseDueText(text, todayNum())
	if not ok then
		noctalia.notify(APP, "Not a date. Try 2026-10-31, 31.10, fri, +3 or 2w")
	end
	return ok, ymd
end

-- Validate and save a due-date text ("" clears the date).
local function commitDue(t, text)
	if t.creating then return false end -- temp task: never mutate; keep editor open with drafts intact
	local ok, dateStr = parseDue(text)
	if not ok then return false end
	local prev = t.due
	saveTaskDue(t, dateStr, function()
		t.due = prev
		dueDraft = { href = t.href, text = tostring(text or "") }
		dueSeed = dueSeed + 1
		render()
	end)
	return true
end

-- Validate and save a title. Unchanged titles are not written.
local function commitTitle(t, text)
	if t.creating then return false end -- temp task: never mutate; keep editor open with drafts intact
	local s = ((text or ""):match("^%s*(.-)%s*$"))
	if s == "" then
		noctalia.notify(APP, "The title cannot be empty")
		return false
	end
	if s ~= tostring(t.summary) then
		local prev = t.summary
		saveTaskTitle(t, s, function()
			t.summary = prev
			titleDraft = { href = t.href, text = tostring(s or "") }
			titleSeed = titleSeed + 1
			render()
		end)
	end
	return true
end

-- The tag editor: filter-and-add input + suggestion chips + removable tags + due date.
local function tagEditor(t)
	local children = {}
	-- Title: Enter saves; text typed but not submitted is saved on "Done".
	children[#children + 1] = ui.row({ gap = 6, align = "center" }, {
		ui.glyph({ name = "pencil", size = 14, color = "on_surface/0.6" }),
		ui.input({
			key = "title-" .. tostring(t.href) .. "-" .. titleSeed, value = tostring((titleDraft and titleDraft.text) or t.summary or ""),
			placeholder = "Task title", controlSize = "sm",
			flexGrow = 1,
			onChange = function(text)
				titleDraft = { href = t.href, text = tostring(text or "") }
			end,
			onSubmit = function(val)
				if commitTitle(t, val) then render() end
			end,
		}),
	})
	-- Current tags: click to remove.
	local current = t.tags or {}
	if #current > 0 then
		local chips = {}
		for _, tag in ipairs(current) do
			chips[#chips + 1] = tagChip("× " .. tostring(tag), function() removeTagFrom(t, tag) end)
		end
		children[#children + 1] = ui.row({ gap = 4, align = "center" }, chips)
	end

	-- Filter input with a tag glyph (same layout as the due-date row).
	-- Stable key + no `value` prop => uncontrolled buffer
	-- survives the per-keystroke re-render.
	children[#children + 1] = ui.row({ gap = 6, align = "center" }, {
		ui.glyph({ name = "tag", size = 14, color = "on_surface/0.6" }),
		ui.input({
			key = "tagquery-" .. tagSeed,
			placeholder = "Filter or new tag… (Enter adds)", controlSize = "sm",
			flexGrow = 1,
			onChange = function(text)
				tagQuery = tostring(text or "")
				render()
			end,
			onSubmit = function(val)
				local tag = (((val ~= nil and val) or tagQuery or ""):match("^%s*(.-)%s*$"))
				tag = (tag:gsub(",", ""))
				if #tag > 0 then
					addTagTo(t, tag)
				end
				tagQuery = ""
				tagSeed = tagSeed + 1
				render()
			end,
		}),
	})

	-- Suggestion chips: existing tags matching the query, not yet on this task.
	local q = (tagQuery or ""):lower()
	local matches = {}
	for _, tag in ipairs(collectAllTags()) do
		if not taskHasTag(t, tag) then
			if q == "" or tostring(tag):lower():find(q, 1, true) then
				matches[#matches + 1] = tag
			end
		end
	end
	local chips = {}
	for i = 1, math.min(#matches, 8) do
		chips[#chips + 1] = tagChip(matches[i], function() addTagTo(t, matches[i]) end)
	end
	if #chips > 0 then
		children[#children + 1] = ui.row({ gap = 4, align = "center" }, chips)
	elseif q ~= "" then
		children[#children + 1] = ui.label({ text = "↵ creates \"" .. tagQuery .. "\"", color = "on_surface/0.6" })
	end

	-- Due date editor: prefilled, Enter saves; empty Enter clears.
	-- Text typed but not submitted is saved when "Done" is clicked.
	local dy, dm, dd
	if t.due then
		dy, dm, dd = tostring(t.due):match("^(%d%d%d%d)(%d%d)(%d%d)")
	end
	local prefilled = dy and (dy .. "-" .. dm .. "-" .. dd) or ""
	children[#children + 1] = ui.row({ gap = 6, align = "center" }, {
		ui.glyph({ name = "calendar", size = 14, color = "on_surface/0.6" }),
		ui.input({
			key = "due-" .. tostring(t.href) .. "-" .. dueSeed, value = tostring((dueDraft and dueDraft.text) or prefilled),
			placeholder = "e.g. 31.10, fri, +3, 2w (empty clears)", controlSize = "sm",
			flexGrow = 1,
			-- remember the text only; no render() here, so typing is not disturbed
			onChange = function(text)
				dueDraft = { href = t.href, text = tostring(text or "") }
			end,
			onSubmit = function(val)
				-- on a format error keep what was typed, so it can be corrected
				if commitDue(t, val) then render() end
			end,
		}),
	})

	-- Quick dates: click to set and save at once.
	local picks = {}
	for _, c in ipairs(dueChips(todayNum())) do
		picks[#picks + 1] = tagChip(c.label, function()
			if t.creating then return end -- temp task: keep editor open with drafts intact
			-- deliberate: chip click overrides any unsent typed due draft (the user chose the quick-date path)
			dueDraft = nil
			local prevDue = t.due
			saveTaskDue(t, c.ymd, function()
				t.due = prevDue
				dueSeed = dueSeed + 1 -- re-create the field so it shows the restored value
				render()
			end)
			dueSeed = dueSeed + 1
		end)
	end
	for i = 1, #picks, CHIPS_PER_ROW do
		local line = {}
		for j = i, math.min(i + CHIPS_PER_ROW - 1, #picks) do line[#line + 1] = picks[j] end
		children[#children + 1] = ui.row({ gap = 4, align = "center" }, line)
	end

	children[#children + 1] = ui.button({
		text = "Done", variant = "ghost",
		onClick = function()
			-- drafts live in titleDraft/dueDraft continuously; they are cleared by the `e`-toggle and on close — never discarded here
			local tDraft, dDraft = titleDraft, dueDraft
			-- what is pending for this task
			local newTitle, newDue, hasDue = nil, nil, false
			if tDraft and tDraft.href == t.href then
				local s = (tDraft.text:match("^%s*(.-)%s*$"))
				if s == "" then
					noctalia.notify(APP, "The title cannot be empty")
					return -- keep drafts intact; editor stays open
				end
				if s ~= tostring(t.summary) then newTitle = s end
			end
			if dDraft and dDraft.href == t.href and dDraft.text ~= prefilled then
				local ok, dateStr = parseDue(dDraft.text)
				if not ok then
					return -- keep drafts intact; editor stays open
				end
				newDue, hasDue = dateStr, true
			end

			if t.creating then return end -- temp task: keep editor open with drafts intact, no write attempt
			local prevSummary, prevDue = t.summary, t.due
			-- on write failure: restore prior values and re-open the editor — drafts are still live in titleDraft/dueDraft (prefilled into the inputs)
			local function restore()
				t.summary = prevSummary
				t.due = prevDue
				if editingTask == nil then editingTask = t end -- re-open only if the user left it closed
				tagQuery = ""
				render()
			end
			editingTask = nil
			tagQuery = ""
			if newTitle and hasDue then
				saveTaskTitleAndDue(t, newTitle, newDue, restore)
			elseif newTitle then
				saveTaskTitle(t, newTitle, restore)
			elseif hasDue then
				saveTaskDue(t, newDue, restore)
			else
				titleDraft, dueDraft = nil, nil -- nothing to save; close cleanly
				render()
			end
		end,
	})

	return ui.column({ gap = 6, padding = 8, paddingLeft = 40 }, children)
end

-- Selection cursor bar: thin accent strip on the left of the selected row/card (DESIGN:
-- selection_bar = accent; never fill alone). An invisible 3px slot stays in layout when
-- unselected so rows do not jump between selection changes.
local hoverDirty = false
local function hoverSet(href, state)
	local on = (state == "true" or state == true)
	if on then
		if hoveredHref ~= href then hoveredHref = href; hoverDirty = true; panel.setNeedsFrameTick(true) end
	else
		if hoveredHref == href then hoveredHref = nil; hoverDirty = true; panel.setNeedsFrameTick(true) end
	end
end

-- Coalesced re-render: a hover enter/leave only flags dirty, the next frame does the work.
function onFrameTick()
	if hoverDirty then
		hoverDirty = false
		render()
		panel.setNeedsFrameTick(false)
	end
end

local function cardFill(selected, hovered)
	if selected then return "on_surface/0.12" end
	if hovered then return "on_surface/0.09" end
	return nil
end

local function selectionBar(selected)
	return ui.box({ width = 3, fill = selected and "primary" or nil })
end

-- One task row: circle completes, pencil toggles the editor, due date next to tags.
local function taskRow(task)
	local tags = task.tags or {}
	local children = {
		ui.dragSource({
			key = "grip-" .. tostring(task.href or task.summary),
			dragType = "item", payload = tostring(task.href or task.summary),
			previewAncestor = 1, liftFromLayout = true, width = 24, height = 24,
		}, { ui.glyph({ name = "menu-2", size = 14, color = "on_surface/0.6" }) }),
		ui.button({ glyph = "circle", variant = "ghost", onClick = function() completeTask(task) end }),
		ui.label({ text = tostring(task.summary), fontSize = 12, maxLines = 1, flexGrow = 1 }),
	}
	for i = 1, math.min(#tags, 2) do
		children[#children + 1] = tagChip(tags[i])
	end
	local dueText, overdue = dueInfo(task.due)
	if dueText then
		children[#children + 1] = dueChip(dueText, overdue)
	end
	local active = (editingTask == task)
	children[#children + 1] = ui.button({
		glyph = "pencil", variant = "ghost",
		onClick = function()
			if active then
				editingTask = nil
			else
				editingTask = task
			end
			tagQuery = ""
			dueDraft = nil
			titleDraft = nil
			render()
		end,
	})
	local href = tostring(task.href or task.summary)
	local selected = (selectedHref ~= nil and href == tostring(selectedHref))
	return ui.row({
		key = "task-" .. href,
		gap = 6,
		align = "stretch",
		fill = cardFill(selected, hoveredHref == href) or "on_surface/0.05",
		radius = selected and 4 or nil,
		onHover = function(state) hoverSet(href, state) end,
		tooltip = (#tags > 0) and table.concat(tags, ", ") or nil,
	}, {
		selectionBar(selected),
		ui.row({ gap = 8, align = "center", flexGrow = 1 }, children),
	})
end


-- A completed task: dimmed at the end of the list with a "Done" marker (no timer, no Undo).
local function doneRow(task)
	local href = tostring(task.href or task.summary)
	local selected = (selectedHref ~= nil and href == tostring(selectedHref))
	return ui.row({
		key = "done-" .. href,
		gap = 6,
		align = "stretch",
		opacity = 0.45,
		fill = cardFill(selected, hoveredHref == href) or "on_surface/0.05",
		radius = selected and 4 or nil,
		onHover = function(state) hoverSet(href, state) end,
	}, {
		selectionBar(selected),
		ui.row({ gap = 8, align = "center", flexGrow = 1 }, {
			ui.glyph({ name = "check", size = 12, color = "tertiary" }),
			ui.label({ text = tostring(task.summary), fontSize = 11, maxLines = 1, flexGrow = 1 }),
			ui.label({ text = "Done", fontSize = 9, color = "on_surface/0.55", fontWeight = "bold" }),
		}),
	})
end

function onRefreshClicked() requestRefresh() end

-- Clear all recently completed tasks from the panel immediately (local-only;
-- done rows are a display window, not server state).
local function clearDoneRows()
	for _, t in ipairs(doneRows) do dismissedDone[tostring(t.href)] = true end
	rebuildVisible()
	render()
end

function onClearDoneClicked() clearDoneRows() end

-- Drag reorder (Story 1.4): move dragged href into the insertion point, in-memory only.
function onReorder(payload, value)
	local dragged = tostring(payload or "")
	if dragged == "" then return end
	-- only the shown slice participates; tail tasks keep their relative order after it
	local shownN = math.min(#visible, MAX_ROWS)
	local cur = {}
	for i = 1, shownN do cur[#cur + 1] = tostring(visible[i].href) end
	local from = nil
	for i, h in ipairs(cur) do if h == dragged then from = i break end end
	if not from then return end
	table.remove(cur, from)
	if value == "end" then
		cur[#cur + 1] = dragged
	else
		local anchor = string.match(tostring(value or ""), "^before:(.+)$")
		if not anchor then return end
		if anchor == dragged then return end -- drop on own top zone: no-op
		local idx = nil
		for i, h in ipairs(cur) do if h == anchor then idx = i break end end
		if idx then table.insert(cur, idx, dragged) else return end -- unknown anchor: no-op
	end
	setOrder(cur)
	rebuildVisible()
	render()
end

loadViewState()

-- Keyboard navigation (Story 1.2): single href selection in memory, open rows only.
local function selectedTask()
	if not selectedHref then return nil end
	for _, t in ipairs(visible) do
		if tostring(t.href) == tostring(selectedHref) then return t end
	end
	selectedHref = nil -- stale selection: prune instead of acting on a vanished row
	return nil
end

local function focusComposer()
	-- fresh key makes the host create the input with focus once (no steal elsewhere)
	inputSeed = inputSeed + 1
	composerFocusPending = true
	render()
end

local function selectedTaskAny()
	if not selectedHref then return nil end
	for _, t in ipairs(tasks or {}) do
		if tostring(t.href) == tostring(selectedHref) then return t end
	end
	selectedHref = nil -- stale selection: prune instead of acting on a vanished row
	return nil
end

-- Horizontal cursor move in board view: step to the nearest card in an adjacent lane,
-- skipping empty lanes. No-op in list view and at edges; selection starts on the first card.
local function moveLane(dir)
	if viewMode ~= "board" then return end
	local byLane = { ready = {}, in_progress = {}, done = {} }
	for _, t in ipairs(boardFlat) do byLane[boardLaneOf(t)][#byLane[boardLaneOf(t)] + 1] = t end
	local cur = selectedTaskAny()
	if not cur then
		for _, lane in ipairs(LANE_ORDER) do
			if byLane[lane][1] then selectedHref = tostring(byLane[lane][1].href); render(); return end
		end
	return
	end
	local curLane = boardLaneOf(cur)
	local curIdx = 0
	for i, t in ipairs(byLane[curLane]) do if tostring(t.href) == tostring(cur.href) then curIdx = i break end end
	local laneIdx = 1
	for i, lane in ipairs(LANE_ORDER) do if lane == curLane then laneIdx = i break end end
	laneIdx = laneIdx + dir
	while laneIdx >= 1 and laneIdx <= #LANE_ORDER do
		local list = byLane[LANE_ORDER[laneIdx]]
		if #list > 0 then
			local i = math.min(curIdx, #list)
			selectedHref = tostring(list[i].href)
			render()
			return
		end
		laneIdx = laneIdx + dir
	end
end


-- A ready card (open, not IN-PROCESS): no-op. A done/IN_PROGRESS card goes to NEEDS-ACTION.
local function setReadyFromAny(ics)
	return edit(ics, { "STATUS", "PERCENT-COMPLETION", "COMPLETED" }, { "STATUS:NEEDS-ACTION" })
end

-- An in-progress card (any prior state): one write to IN-PROCESS.
local function setInProgressFromAny(ics)
	return edit(ics, { "STATUS", "PERCENT-COMPLETION", "COMPLETED" }, { "STATUS:IN-PROCESS" })
end


-- Reopen a done task via the same single-write edit as the ready-drop path.
local function reopenTaskByWrite(t)
	local prevStatus = tostring(t.status or "")
	local wasDone = t.done and true or false
	t.done = false; t.status = "NEEDS-ACTION"
	rebuildVisible(); render()
	updateTask(t, "Reopen", setReadyFromAny, function()
		-- write failed: restore prior state (incl. done/in_progress lanes)
		t.status = prevStatus
		t.done = wasDone
		rebuildVisible(); render()
	end)
end

-- Click/D toggle: expand the selected card's inline description line (click selects the card first).
-- Any press while a line is shown retracts it; otherwise show for the selected card if it has one.
local function toggleDescriptionFor(t)
	if not t then return end
	selectedHref = tostring(t.href)
	if pinnedDescription ~= nil then
		pinnedDescription = nil
	elseif tostring(t.description or "") ~= "" then
		pinnedDescription = tostring(t.href)
	end
	render()
end

function onKey(chordRaw, pressed)
	local chord = tostring(chordRaw or ""):lower()
	if not pressed then return end
	if chord == "v" then onToggleView(); return end
	if chord == "g" then focusComposer(); return end
	if chord == "c" then if viewMode == "list" then clearDoneRows() end; return end
	-- Tab/Shift-Tab: status cycle READY → IN_PROGRESS → DONE → READY (both views, wraps at the end).
	if chord == "tab" or chord == "shift+tab" then
		local t = selectedTaskAny()
		if not t then return end
		if t.done then
			reopenTaskByWrite(t) -- DONE → READY (wrap): reopen via the existing path
		elseif tostring(t.status or "") == "IN-PROCESS" then
			completeTask(t) -- IN_PROGRESS → DONE (existing write path; rolls back on failure)
		else
			if t.creating then return end -- temp task: never optimistically mutate
			-- READY → IN_PROGRESS (existing lane-drop write pattern, rolled back on failure)
			local prevStatus = tostring(t.status or "")
			t.done = false; t.status = "IN-PROCESS"
			rebuildVisible(); render()
			updateTask(t, "Start in progress", setInProgressFromAny, function()
				t.status = prevStatus
				rebuildVisible(); render()
			end)
		end
		return
	end
	-- D: pin/unpin the selected board card's inline description line (no-op elsewhere / when absent).
	if chord == "d" then
		if viewMode ~= "board" then return end
		toggleDescriptionFor(selectedTaskAny())
		return
	end
	if chord == "left" then moveLane(-1); return end
	if chord == "right" then moveLane(1); return end
	local navList = (viewMode == "board" and boardFlat or visible)
	if chord == "up" or chord == "k" then
		local idx = nil
		for i, t in ipairs(navList) do
			if tostring(t.href) == tostring(selectedHref) then idx = i break end
		end
		if idx == nil then
			selectedHref = navList[1] and tostring(navList[1].href) or nil
			render()
			return
		end
		if idx <= 1 then focusComposer(); return end
		selectedHref = tostring(navList[idx - 1].href)
		render()
		return
	end
	if chord == "down" or chord == "j" then
		local idx = nil
		for i, t in ipairs(navList) do
			if tostring(t.href) == tostring(selectedHref) then idx = i break end
		end
		if idx == nil then
			selectedHref = navList[1] and tostring(navList[1].href) or nil
			render()
			return
		end
		if idx >= #navList then render(); return end -- clamp at last row
		selectedHref = tostring(navList[idx + 1].href)
		render()
		return
	end
	if chord == "return" then
		local t = selectedTaskAny()
		if t then
			if t.done then reopenTaskByWrite(t) else completeTask(t) end
		end
		return
	end
	if chord == "e" then
		if viewMode == "board" then return end -- editor expansion stays list-only
		local t = selectedTask()
		if t then
			if editingTask == t then
				editingTask = nil
			else
				editingTask = t
			end
			tagQuery = ""; dueDraft = nil; titleDraft = nil
			render()
		end
		return
	end
end

function onAddSubmit(value)
	local text = tostring(value or "")
	if text == "" then return end
	pendingComposerValue = nil -- clear any stale draft before the attempt
	addTask(text, function()
		-- write failed: recreate the composer with the same text so nothing is lost
		pendingComposerValue = text
		inputSeed = inputSeed + 1
		composerFocusPending = true
		render()
	end)
	inputSeed = inputSeed + 1 -- fresh key: host creates the composer focused once (stays put for next task)
	composerFocusPending = true
	render()
end

-- Board view: fixed lane columns (AD-3). No drag, no editor expansion, no done rows.
-- Board card: text only (no buttons) — drag&drop and bindings move tasks.
local function boardCard(t)
	local selected = (selectedHref ~= nil and tostring(t.href) == tostring(selectedHref))
	local desc = tostring(t.description or "")
	local tags = t.tags or {}
	local dueText, overdue = dueInfo(t.due)
	local kids = {}
	-- title line: done marker (check) in front of the text on the same line
	local titleText = tostring(t.summary or "")
	if t.done then titleText = "✓ " .. titleText end
	kids[#kids + 1] = ui.label({ text = titleText, fontSize = 12, fontWeight = "bold", maxLines = 2, maxWidth = 165 })
	-- meta row: due chip + tag chips
	local metaRow = {}
	if dueText then metaRow[#metaRow + 1] = dueChip(dueText, overdue) end
	for i = 1, math.min(#tags, 2) do metaRow[#metaRow + 1] = tagChip(tags[i]) end
	if #metaRow > 0 then
		kids[#kids + 1] = ui.row({ gap = 4, align = "center" }, metaRow)
	end
	-- D-key pins the description as a third line (single card only; no placeholder when absent).
	if desc ~= "" and pinnedDescription == tostring(t.href) then
		kids[#kids + 1] = ui.row({
			fill = "on_surface/0.08", radius = 4, paddingH = 6, paddingV = 3, align = "start",
		}, {
			ui.label({ text = desc, fontSize = 9, color = "on_surface/0.75", maxLines = 2, maxWidth = 155 }),
		})
	end
	local href = tostring(t.href or t.summary)
	return ui.dragSource({
		key = "board-" .. href,
		dragType = "task", payload = href,
		previewAncestor = 0, grabCursor = false,
		paddingH = 8, paddingV = 6, radius = 4,
		fill = cardFill(selected, hoveredHref == href) or "on_surface/0.05",
		opacity = t.done and 0.5 or nil,
		onClick = function()
			local f
			for _, x in ipairs(tasks or {}) do if tostring(x.href) == href then f = x break end end
			toggleDescriptionFor(f)
		end,
	}, {
		ui.row({ gap = 6, align = "stretch", tooltip = desc ~= "" and desc or nil, onHover = function(state) hoverSet(href, state) end }, {
			selectionBar(selected),
			ui.column({ gap = 2, flexGrow = 1 }, kids),
		}),
	})
end


-- Lane drop: READY/IN_PROGRESS/DONE — one server write per move (AD-3).
function onLaneDrop(payload, lane)
	local dragged = tostring(payload or "")
	if dragged == "" then return end
	for _, t in ipairs(tasks or {}) do
		if tostring(t.href) == dragged then
			local status = tostring(t.status or "")
			if lane == "done" and not t.done then
				completeTask(t) -- server write + local done state (existing path)
			elseif lane == "ready" and (status ~= "NEEDS-ACTION" or t.done) then
				reopenTaskByWrite(t)
			elseif lane == "in_progress" and status ~= "IN-PROCESS" then
				t.done = false; t.status = "IN-PROCESS"
				rebuildVisible(); render()
				updateTask(t, "Start in progress", setInProgressFromAny)
			end
			return
		end
	end
end

local function renderBoardTree()
	boardFlat = {}
	local byLane = { ready = {}, in_progress = {}, done = {} }
	for _, t in ipairs(tasks or {}) do
		local lane = boardLaneOf(t)
		byLane[lane][#byLane[lane] + 1] = t
	end
	local columns = {}
	for _, lane in ipairs(LANE_ORDER) do
		local cards = byLane[lane]
		local cardChildren = {}
		if #cards == 0 then
			cardChildren[1] = ui.label({ text = "—", color = "on_surface/0.55" })
		else
			for _, t in ipairs(cards) do
				boardFlat[#boardFlat + 1] = t
				cardChildren[#cardChildren + 1] = boardCard(t)
			end
		end
		columns[#columns + 1] = ui.column({ gap = 3, flexGrow = 1, minWidth = 170 }, {
			ui.dropZone({
				key = "lane-" .. lane, accepts = { "task" }, value = lane, onDrop = "onLaneDrop",
				direction = "column", gap = 3, paddingV = 2, radius = 4,
			}, {
				ui.label({ text = LANE_LABELS[lane] .. " (" .. #cards .. ")", fontSize = 10, color = LANE_TOKENS[lane], fontWeight = "bold" }),
				ui.column({ gap = 3 }, cardChildren),
			}),
		})
	end
	return ui.scroll({ gap = 4, flexGrow = 1, revealKey = selectedHref and ("board-" .. tostring(selectedHref)) or nil }, {
		ui.row({ gap = 6, align = "stretch" }, columns),
	})
end

function onToggleView() viewMode = (viewMode == "list" and "board" or "list"); saveViewState(); render() end

render = function()
	local shown = math.min(#visible, MAX_ROWS)

	local headerChildren = {
		ui.label({ text = "Tasks", fontSize = 16, fontWeight = "bold", color = "primary", flexGrow = 1 }),
	}
	if #doneRows > 0 then
		headerChildren[#headerChildren + 1] = ui.label({ text = tostring(#doneRows), fontSize = 11, color = "on_surface/0.6" })
		headerChildren[#headerChildren + 1] = ui.button({
			glyph = "close", variant = "ghost",
			tooltip = "Clear done (" .. #doneRows .. ")",
			onClick = "onClearDoneClicked",
		})
	end
	headerChildren[#headerChildren + 1] = ui.button({
		text = (viewMode == "list" and "Board" or "List"), variant = "ghost", controlSize = "sm",
		onClick = "onToggleView", tooltip = "Toggle list/board view (v)",
	})
	headerChildren[#headerChildren + 1] = ui.button({ glyph = "refresh", variant = "ghost", onClick = "onRefreshClicked" })
	local header = ui.row({ gap = 8, align = "center" }, headerChildren)

	local input = ui.input({
		key = "newtask-" .. inputSeed, value = pendingComposerValue or "", focus = composerFocusPending or nil,
		placeholder = "New task… (Enter to add; !fri = due Friday)", onSubmit = "onAddSubmit",
	})

	local rows = {}
	if #visible == 0 then
		rows[1] = ui.column({ align = "center", gap = 6, paddingV = 24 }, {
			ui.glyph({ name = "check", size = 32, color = "primary" }),
			ui.label({ text = "All done!", color = "on_surface/0.6" }),
		})
	else
		-- thin insertion zones around each row (drag reorder); drag is mouse-only
		for i = 1, shown do
			local t = visible[i]
			rows[#rows + 1] = ui.dropZone({
				key = "zone-before-" .. tostring(t.href or t.summary), accepts = { "item" }, value = "before:" .. tostring(t.href or t.summary), onDrop = "onReorder",
				height = 3, expandOnDrag = true, hitSlop = 48,
			})
			rows[#rows + 1] = taskRow(t)
			if editingTask == t then
				rows[#rows + 1] = tagEditor(t)
			end
		end
		-- zone after the last row: append at end
		rows[#rows + 1] = ui.dropZone({
			key = "zone-end", accepts = { "item" }, value = "end", onDrop = "onReorder",
			height = 3, expandOnDrag = true, hitSlop = 48,
		})
		if #visible > MAX_ROWS then
			rows[#rows + 1] = ui.label({
				text = "Showing the first " .. MAX_ROWS .. " of " .. #visible .. " open",
				color = "on_surface/0.6",
			})
		end
	end

	-- recently completed tasks: at the end, until their time is up
	for _, t in ipairs(doneRows) do
		rows[#rows + 1] = doneRow(t)
	end

	if viewMode == "board" then
		panel.render(ui.column({ gap = 8, padding = 12, height = ROOT_HEIGHT }, {
			header,
			input,
			ui.separator({}),
			renderBoardTree(),
		}))
	else
		panel.render(ui.column({ gap = 8, padding = 12, height = ROOT_HEIGHT }, {
			header,
			input,
			ui.separator({}),
			ui.scroll({ gap = 8, flexGrow = 1, align = "center", revealKey = selectedHref and ("task-" .. tostring(selectedHref)) or nil }, {
				ui.column({ width = 420, gap = 8 }, rows),
			}),
		}))
	end
	composerFocusPending = false
end

function onClose()
	hoveredHref = nil
	selectedHref = nil
end

function onOpen(_context)
	local ok, err = pcall(function()
		rebuildVisible()
		render()
	end)
	if not ok then report("onOpen-render", err) end
	requestRefresh()
end

-- (no second-tick work: done rows are derived from server state, not a timed window)
function update() end

noctalia.state.watch("tasks", function(value)
	local ok, err = pcall(function()
		tasks = value or {}
		for _, t in ipairs(tasks) do
			if t.due ~= nil then t.due = tostring(t.due) end
		end
		-- drop the editor if its task vanished
		if editingTask then
			local href = editingTask.href
			local found
			for _, t in ipairs(tasks) do
				if t.href == href then found = t break end
			end
			editingTask = found
			if not found then tagQuery = "" end
		end
		rebuildVisible()
		render()
	end)
	if not ok then report("watch-tasks", err) end
end)

noctalia.state.watch("dav", function(value)
	dav = value
end)
