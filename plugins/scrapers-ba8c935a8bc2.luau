-- Scrapers in the YAML format of the community as sources of Arcus.
--
-- A scraper's actions fetch an HTML page and read it with XPath, fetch JSON and read it with GJSON
-- paths, or run a program that gets JSON and writes JSON. The script reads the format from its
-- public description. The scrapers are the YAML files in the plugin's own folder: those of
-- installed packages, and any the user puts there. What a scraper asks for that is not run here
-- is told in its notes.

-- The most results a search gives.
local MAX_RESULTS = 50

-- How deep folders are searched for scrapers: packages put theirs one or two levels down.
local MAX_DEPTH = 4

-- Many sites refuse programs that do not look like a browser.
local USER_AGENT =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:140.0) Gecko/20100101 Firefox/140.0"

local GENDERS = {
    male = true,
    female = true,
    transgender_male = true,
    transgender_female = true,
    intersex = true,
    non_binary = true,
}

local MONTHS = {
    "january",
    "february",
    "march",
    "april",
    "may",
    "june",
    "july",
    "august",
    "september",
    "october",
    "november",
    "december",
}

local files = arcus.files

-- Texts ---------------------------------------------------------------------------------------

local function fail(message)
    error(message, 0)
end

local function trim(text)
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- A text that says something, trimmed, or nil.
local function filled(text)
    if type(text) ~= "string" then
        return nil
    end
    text = trim(text)
    return if text ~= "" then text else nil
end

local function starts_with(text, start)
    return text:sub(1, #start) == start
end

local function contains(text, part)
    return text:find(part, 1, true) ~= nil
end

local function replace_all(text, old, new)
    if old == "" then
        return text
    end
    return table.concat(text:split(old), new)
end

-- Runs a function and gives its answer, or nil and the reason without where it was raised.
local function try(work, ...)
    local done, answer = pcall(work, ...)
    if done then
        return answer
    end
    local reason = tostring(answer):gsub("^runtime error: ", ""):gsub("\nstack traceback:.*$", "")
    return nil, trim(reason)
end

-- A list of texts, or one text as a list.
local function texts(value)
    if type(value) == "string" then
        return { value }
    end
    local list = {}
    for _, one in if type(value) == "table" then value else {} do
        if type(one) == "string" then
            table.insert(list, one)
        end
    end
    return list
end

local function text_of(value)
    return if type(value) == "string" then value else nil
end

-- Dates ---------------------------------------------------------------------------------------

local function date_of(year, month, day)
    if not (year and month and day) or year < 1 or month < 1 or month > 12 or day < 1 then
        return nil
    end
    local leap = (year % 4 == 0 and year % 100 ~= 0) or year % 400 == 0
    local days = { 31, if leap then 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    if day > days[month] then
        return nil
    end
    return string.format("%04d-%02d-%02d", year, month, day)
end

-- The day so many days after 1970-01-01.
local function from_days(days)
    local shifted = days + 719468
    local era = shifted // 146097
    local day_of_era = shifted % 146097
    local year_of_era = (day_of_era - day_of_era // 1460 + day_of_era // 36524 - day_of_era // 146096)
        // 365
    local day_of_year = day_of_era - (365 * year_of_era + year_of_era // 4 - year_of_era // 100)
    local part = (5 * day_of_year + 2) // 153
    local month = if part < 10 then part + 3 else part - 9
    local year = year_of_era + era * 400 + (if month <= 2 then 1 else 0)
    if year > 9999 then
        return nil
    end
    return date_of(year, month, day_of_year - (153 * part + 2) // 5 + 1)
end

local function whole(text)
    text = trim(text)
    return if text:match("^[+-]?%d+$") then tonumber((text:gsub("^%+", ""))) else nil
end

local function today()
    return os.time() // 86400
end

-- The parts of a layout written with Go's reference time, "Mon Jan 2 15:04:05 MST 2006"; the
-- longest first, so that "January" goes before "Jan".
local LAYOUT = {
    { "January", "month_name" },
    { "Monday", "word" },
    { "Z07:00", "zone" },
    { "-07:00", "zone" },
    { "-0700", "zone" },
    { "2006", "year" },
    { "Jan", "month_name" },
    { "Mon", "word" },
    { "MST", "zone" },
    { "_2", "day" },
    { "01", "month" },
    { "02", "day" },
    { "06", "short_year" },
    { "15", "clock" },
    { "03", "clock" },
    { "04", "clock" },
    { "05", "clock" },
    { "PM", "word" },
    { "pm", "word" },
    { "1", "month" },
    { "2", "day" },
    { "3", "clock" },
    { "4", "clock" },
    { "5", "clock" },
}

local function next_part(layout)
    local zeros = layout:match("^[.,](0+)") or layout:match("^[.,](9+)")
    if zeros and not layout:sub(#zeros + 2):match("^%d") then
        return "fraction", #zeros + 1
    end
    for _, part in LAYOUT do
        if starts_with(layout, part[1]) then
            return part[2], #part[1]
        end
    end
    return "literal", 1
end

-- How each part of a layout is read: takes the rest of the text and what is known so far, and
-- gives the rest after it, or nil when it does not fit.
local read_part = {}

local function number_reader(field, most)
    return function(rest, found)
        local digits = rest:match("^" .. string.rep("%d?", most)) or ""
        if digits == "" then
            return nil
        end
        if field then
            found[field] = tonumber(digits)
        end
        return rest:sub(#digits + 1)
    end
end

read_part.year = number_reader("year", 4)
read_part.month = number_reader("month", 2)
read_part.clock = number_reader(nil, 2)

local read_day = number_reader("day", 2)
function read_part.day(rest, found)
    return read_day(rest:gsub("^%s+", ""), found)
end

local read_short_year = number_reader("year", 2)
function read_part.short_year(rest, found)
    rest = read_short_year(rest, found)
    if rest then
        -- As Go does: 69 to 99 are the 1900s, the rest the 2000s.
        found.year += if found.year >= 69 then 1900 else 2000
    end
    return rest
end

local function word_of(rest)
    return rest:match("^[%a\128-\255]*") or ""
end

function read_part.month_name(rest, found)
    local word = word_of(rest)
    if #word < 3 then
        return nil
    end
    for number, name in MONTHS do
        if starts_with(name, word:lower()) then
            found.month = number
            return rest:sub(#word + 1)
        end
    end
    return nil
end

function read_part.word(rest)
    return rest:sub(#word_of(rest) + 1)
end

function read_part.zone(rest)
    return (rest:gsub("^[%w+:-]+", ""))
end

function read_part.fraction(rest)
    return (rest:gsub("^[.,]%d*", ""))
end

-- A text read with a Go layout. What a layout does not name leaves the date unknown.
local function date_by_layout(text, layout)
    local found = {}
    local rest = trim(text)
    layout = trim(layout)
    while layout ~= "" do
        local part, length = next_part(layout)
        if part ~= "literal" then
            rest = read_part[part](rest, found)
        elseif layout:match("^%s") then
            rest = rest:gsub("^%s+", "")
        elseif rest ~= "" and rest:sub(1, 1):lower() == layout:sub(1, 1):lower() then
            rest = rest:sub(2)
        else
            rest = nil
        end
        if not rest then
            return nil
        end
        layout = layout:sub(length + 1)
    end
    return date_of(found.year, found.month, found.day)
end

local function read_date(text, layout)
    local word = trim(text):lower()
    if word == "today" then
        return from_days(today())
    elseif word == "yesterday" then
        return from_days(today() - 1)
    elseif trim(layout):lower() == "unix" then
        local seconds = whole(text)
        return if seconds then from_days(seconds // 86400) else nil
    end
    return date_by_layout(text, layout)
end

-- A text that starts with a valid YYYY-MM-DD, as that date.
local function valid_date(text)
    if not text then
        return nil
    end
    return date_by_layout(trim(text):sub(1, 10), "2006-01-02")
end

-- Reading a definition ------------------------------------------------------------------------

local function add_note(notes, note)
    if not table.find(notes, note) then
        table.insert(notes, note)
    end
end

local function read_replaces(value)
    if type(value) ~= "table" then
        fail("a replace is no list")
    end
    local list = {}
    for _, item in value do
        local pattern = if type(item) == "table" then text_of(item.regex) else nil
        if not pattern then
            fail("a replace has no regex")
        end
        local regex, reason = try(arcus.regex.new, pattern)
        if not regex then
            fail(reason)
        end
        table.insert(list, { regex = regex, with = text_of(item.with) or "" })
    end
    return list
end

local function apply_replaces(text, replaces)
    for _, replace in replaces do
        text = replace.regex:replace(text, replace.with)
    end
    return text
end

local ACTIONS = { scrapeXPath = "xpath", scrapeJson = "json", script = "script" }

-- The action of a key; nil, with a note, for kinds that are not run.
local function read_action(value, key, notes)
    local name = if type(value) == "table" then text_of(value.action) else nil
    if not name then
        fail(`{key} has no action`)
    end
    local kind = ACTIONS[name]
    if not kind then
        add_note(notes, `{key}: the action “{name}” is not supported`)
        return nil
    end
    local script = texts(value.script)
    if kind == "script" and #script == 0 then
        fail(`{key} runs a script but names none`)
    elseif kind ~= "script" and not text_of(value.scraper) then
        fail(`{key} names no scraper`)
    end
    local replaces = {}
    if type(value.queryURLReplace) == "table" then
        for placeholder, list in value.queryURLReplace do
            replaces[placeholder] = read_replaces(list)
        end
    end
    return {
        kind = kind,
        scraper = text_of(value.scraper),
        script = script,
        address = text_of(value.queryURL),
        replaces = replaces,
    }
end

-- The actions of a "…ByURL" key, each for addresses that contain one of its patterns.
local function read_url_actions(value, key, notes)
    if type(value) ~= "table" then
        fail(`{key} is no list`)
    end
    local list = {}
    for _, item in value do
        local patterns = texts(if type(item) == "table" then item.url else nil)
        if #patterns == 0 then
            fail(`an entry of {key} has no url`)
        end
        local action = read_action(item, key, notes)
        if action then
            table.insert(list, { patterns = patterns, action = action })
        end
    end
    return list
end

local read_field

-- The steps of `postProcess` that carry something; each gives a step for `run_steps`.
local STEPS = {
    replace = function(body)
        return { "replace", read_replaces(body) }
    end,
    map = function(body)
        if type(body) ~= "table" then
            fail("a map step is no mapping")
        end
        return { "map", body }
    end,
    parseDate = function(body)
        return { "date", text_of(body) or "" }
    end,
    subtractDays = function()
        return { "days_ago" }
    end,
    feetToCm = function()
        return { "feet_to_cm" }
    end,
    lbToKg = function()
        return { "pounds_to_kg" }
    end,
    subScraper = function(body, notes)
        return { "page", read_field(body, notes) }
    end,
}

function read_field(value, notes)
    if type(value) == "string" then
        return { selector = value, steps = {} }
    elseif type(value) ~= "table" then
        fail("a field is neither a selector nor a mapping")
    end
    local steps = {}
    -- The older keys on the field itself run in this order, before the listed steps.
    for _, key in { "replace", "subScraper", "subscraper", "parseDate" } do
        if value[key] ~= nil and not (key == "subscraper" and value.subScraper) then
            local step = if key == "subscraper" then "subScraper" else key
            table.insert(steps, STEPS[step](value[key], notes))
        end
    end
    for _, item in if type(value.postProcess) == "table" then value.postProcess else {} do
        if type(item) ~= "table" then
            fail("a step of postProcess is no mapping")
        end
        for name, body in item do
            if STEPS[name] then
                table.insert(steps, STEPS[name](body, notes))
            else
                add_note(notes, `the step “{name}” is not run`)
            end
            break
        end
    end
    return {
        selector = text_of(value.selector),
        fixed = text_of(value.fixed),
        concat = text_of(value.concat),
        split = text_of(value.split),
        steps = steps,
    }
end

-- The keys that tell a field from an object made of fields.
local FIELD_KEYS = {
    "selector",
    "fixed",
    "postProcess",
    "concat",
    "split",
    "replace",
    "subScraper",
    "parseDate",
}

local function is_field(value)
    if type(value) ~= "table" then
        return true
    end
    for _, key in FIELD_KEYS do
        if value[key] ~= nil then
            return true
        end
    end
    return false
end

-- The fields of an object by their names in lower case, and the objects within it. What lies
-- deeper, such as a studio's parent, is not kept by the library.
local function read_fields(value, notes, inner)
    local fields, objects = {}, {}
    for name, body in value do
        name = name:lower()
        if is_field(body) then
            fields[name] = read_field(body, notes)
        elseif not inner then
            objects[name] = read_fields(body, notes, true).fields
        end
    end
    return { fields = fields, objects = objects }
end

-- The mappings of "xPathScrapers" or "jsonScrapers" by name.
local function read_mappings(value, notes)
    local mappings = {}
    for name, body in if type(value) == "table" then value else {} do
        local mapping = { common = {} }
        if type(body) == "table" then
            for key, piece in if type(body.common) == "table" then body.common else {} do
                if type(piece) == "string" then
                    table.insert(mapping.common, { key, piece })
                end
            end
            -- The longest names first, so that "$ab" is not taken for "$a" and "b".
            table.sort(mapping.common, function(a, b)
                return if #a[1] == #b[1] then a[1] < b[1] else #a[1] > #b[1]
            end)
            for _, want in { "scene", "performer" } do
                if type(body[want]) == "table" then
                    mapping[want] = read_fields(body[want], notes)
                end
            end
        end
        mappings[name] = mapping
    end
    return mappings
end

local function random_letters()
    local letters = {}
    for _ = 1, 16 do
        table.insert(letters, string.char(96 + math.random(26)))
    end
    return table.concat(letters)
end

local function seconds_of(value)
    return tonumber(trim(text_of(value) or "")) or 2
end

-- How pages are fetched: headers and cookies, and what a browser does with them.
local function read_driver(value)
    local driver = { headers = {}, cookies = {} }
    if type(value) ~= "table" then
        return driver
    end
    local function list(of)
        return if type(of) == "table" then of else {}
    end
    if value.useCDP == "true" then
        driver.browser = { sleep = seconds_of(value.sleep), clicks = {} }
        for _, click in list(value.clicks) do
            local xpath = text_of(list(click).xpath)
            if xpath then
                table.insert(driver.browser.clicks, { xpath = xpath, sleep = seconds_of(click.sleep) })
            end
        end
    end
    for _, header in list(value.headers) do
        local key = filled(list(header).Key)
        if key then
            driver.headers[key] = text_of(header.Value) or ""
        end
    end
    for _, set in list(value.cookies) do
        set = list(set)
        for _, cookie in list(set.Cookies) do
            cookie = list(cookie)
            if (text_of(cookie.Name) or "") ~= "" then
                table.insert(driver.cookies, {
                    url = text_of(set.CookieURL) or "",
                    name = cookie.Name,
                    value = text_of(cookie.Value)
                        or (if cookie.ValueRandom ~= nil then random_letters() else ""),
                    domain = if (cookie.Domain or "") ~= "" then cookie.Domain else nil,
                    path = if (cookie.Path or "") ~= "" then cookie.Path else nil,
                })
            end
        end
    end
    return driver
end

local URL_ACTIONS = { "sceneByURL", "performerByURL" }
local ACTION_KEYS = {
    "sceneByName",
    "sceneByQueryFragment",
    "sceneByFragment",
    "performerByName",
    "performerByFragment",
}

local function read_definition(yaml)
    local root, reason = try(arcus.yaml.decode, yaml, { texts = true })
    if reason then
        fail(reason)
    elseif type(root) ~= "table" then
        fail("the file holds no scraper")
    end
    local notes = {}
    local definition = {
        name = filled(root.name),
        notes = notes,
        xpath = read_mappings(root.xPathScrapers, notes),
        json = read_mappings(root.jsonScrapers, notes),
        driver = read_driver(root.driver),
    }
    for _, key in URL_ACTIONS do
        definition[key] = if root[key] ~= nil then read_url_actions(root[key], key, notes) else {}
    end
    for _, key in ACTION_KEYS do
        definition[key] = if root[key] ~= nil then read_action(root[key], key, notes) else nil
    end
    if not definition.name then
        fail("the scraper has no name")
    end
    return definition
end

-- Fetching ------------------------------------------------------------------------------------

-- Whether a cookie for an address goes to a host: the same host, or one below it.
local function cookie_applies(address, host)
    local domain = (arcus.url.host(address) or ""):gsub("^%.+", "")
    return domain ~= "" and (host == domain or host:sub(-#domain - 1) == "." .. domain)
end

local function own_user_agent()
    return filled(arcus.settings.user_agent)
end

local function browser_page(address, driver, text)
    local headers = table.clone(driver.headers)
    local has_agent = false
    for name in headers do
        has_agent = has_agent or name:lower() == "user-agent"
    end
    if not has_agent then
        headers["User-Agent"] = own_user_agent()
    end
    local page, reason = try(arcus.browser.page, {
        url = address,
        headers = headers,
        cookies = driver.cookies,
        sleep = driver.browser.sleep,
        clicks = driver.browser.clicks,
        text = text,
    })
    if not page then
        fail(reason)
    end
    return page
end

local function fetch(address, driver)
    if not address:match("^%s*[Hh][Tt][Tt][Pp][Ss]?://") then
        fail(`“{address}” is no web address`)
    end
    local headers = {}
    local cookies = {}
    if driver then
        headers = table.clone(driver.headers)
        local host = arcus.url.host(address) or ""
        for _, cookie in driver.cookies do
            if cookie_applies(cookie.url, host) then
                table.insert(cookies, `{cookie.name}={cookie.value}`)
            end
        end
    end
    local named = {}
    for name in headers do
        named[name:lower()] = true
    end
    if #cookies > 0 and not named.cookie then
        headers.Cookie = table.concat(cookies, "; ")
    end
    if not named["user-agent"] then
        headers["User-Agent"] = own_user_agent() or USER_AGENT
    end
    local answer, reason = try(arcus.http.request, { url = address, headers = headers })
    if not answer then
        reason = reason:gsub("^the server did not answer: ", "")
        fail(`the site could not be reached: {reason}`)
    elseif answer.status < 200 or answer.status > 299 then
        fail(`the site answered: {answer.status_text}`)
    end
    return answer.body
end

-- The page at an address, ready to be read with selectors.
local function document_at(address, scraper, kind)
    local driver = scraper.definition.driver
    local body = if driver.browser
        then browser_page(address, driver, kind == "json")
        else fetch(address, driver)
    local document, reason =
        try(if kind == "json" then arcus.json.document else arcus.html.parse, body)
    if not document then
        fail(reason)
    end
    return document
end

-- Reading a page ------------------------------------------------------------------------------

local function absolute(address, page)
    if starts_with(address, "data:") then
        return address
    end
    return arcus.url.join(page, address) or address
end

local function numbers(text)
    local found = {}
    for part in text:gmatch("[%d.]+") do
        local number = tonumber(part)
        if number then
            table.insert(found, number)
        end
    end
    return found
end

local function rounded(number)
    return string.format("%d", math.round(number))
end

-- What a step makes of one value; nil drops it.
local APPLY = {
    replace = apply_replaces,
    map = function(value, pairs_of)
        return text_of(pairs_of[value]) or value
    end,
    date = read_date,
    days_ago = function(value)
        local days = whole(value)
        return if days then from_days(today() - days) else nil
    end,
    -- A height such as 5'7", "5 ft 7 in" or 5.5 (feet).
    feet_to_cm = function(value)
        local found = numbers(value)
        return if found[1] then rounded((found[1] * 12 + (found[2] or 0)) * 2.54) else nil
    end,
    pounds_to_kg = function(value)
        local found = numbers(value)
        return if found[1] then rounded(found[1] * 0.45359237) else nil
    end,
}

-- A selector or fixed value with the asked address and the named pieces put in.
local function expand(text, context)
    text = replace_all(text, "{inputURL}", context.asked)
    text = replace_all(text, "{inputHostname}", arcus.url.host(context.asked) or "")
    for _, piece in context.common do
        text = replace_all(text, piece[1], piece[2])
    end
    return text
end

-- The values of one field: selected, joined, put through its steps and split. `context` has the
-- scraper, the kind of its pages, the common pieces, the asked address and that of the page.
local function values_of(field, document, context)
    local found = {}
    if field.fixed then
        found = { expand(field.fixed, context) }
    elseif field.selector then
        local reason
        found, reason = try(document.select, document, expand(field.selector, context))
        if not found then
            fail(reason)
        end
    end
    if field.concat and #found > 1 then
        found = { table.concat(found, field.concat) }
    end
    for _, step in field.steps do
        local kept = {}
        for _, value in found do
            if step[1] == "page" then
                local address = absolute(value, context.page)
                local inner = table.clone(context)
                inner.page = address
                local page = document_at(address, context.scraper, context.kind)
                for _, one in values_of(step[2], page, inner) do
                    table.insert(kept, one)
                end
            else
                table.insert(kept, APPLY[step[1]](value, step[2]))
            end
        end
        found = kept
    end
    local kept = {}
    for _, value in found do
        for _, part in if field.split and field.split ~= "" then value:split(field.split) else { value } do
            if field.split then
                part = trim(part)
            end
            if filled(part) then
                table.insert(kept, part)
            end
        end
    end
    return kept
end

-- Every value of a mapping's fields, by field and by object and field.
local function read_page(mapping, document, context)
    local found = { fields = {}, objects = {}, page = context.page, empty = true }
    local function read(fields, into)
        for name, field in fields do
            into[name] = values_of(field, document, context)
            found.empty = found.empty and #into[name] == 0
        end
    end
    read(mapping.fields, found.fields)
    for name, fields in mapping.objects do
        found.objects[name] = {}
        read(fields, found.objects[name])
    end
    return found
end

-- Scenes and performers -----------------------------------------------------------------------

local list = arcus.json.list

local function names(text)
    local found = {}
    for _, name in (text or ""):split(",") do
        table.insert(found, filled(name))
    end
    return found
end

local function gender_of(text)
    if not text then
        return nil
    end
    local gender = trim(text):lower():gsub("[ -]", "_"):gsub("trans_", "transgender_")
    return if GENDERS[gender] then gender else nil
end

-- A length in milliseconds, written in seconds or as h:mm:ss.
local function length_of(text)
    if not text then
        return nil
    end
    local parts = trim(text):split(":")
    local seconds = 0
    for _, part in parts do
        local number = trim(part):match("^%d+$")
        if not number or #parts > 3 then
            return nil
        end
        seconds = seconds * 60 + tonumber(number)
    end
    return if seconds > 0 and seconds < 1e10 then seconds * 1000 else nil
end

-- A list without what repeats the entry before it.
local function without_repeats(of)
    local kept = {}
    for _, one in of do
        if one ~= kept[#kept] then
            table.insert(kept, one)
        end
    end
    return list(kept)
end

-- The addresses of a result: all of them for the only one.
local function urls_of(found, index, only)
    local urls = {}
    local many, one = found.fields.urls or {}, found.fields.url or {}
    if only then
        table.move(many, 1, #many, 1, urls)
        table.move(one, 1, #one, #urls + 1, urls)
    else
        table.insert(urls, one[index] or many[index])
    end
    for at, url in urls do
        urls[at] = absolute(url, found.page)
    end
    return without_repeats(urls)
end

local function objects_of(fields)
    local found = {}
    fields = fields or {}
    for index, name in fields.name or {} do
        table.insert(found, {
            name = name,
            disambiguation = (fields.disambiguation or {})[index],
            aliases = list(names((fields.aliases or {})[index])),
        })
    end
    return list(found)
end

-- The scene of one result of a page. The only result also takes the studio, performers and tags.
local function scene_of(found, index, only)
    local function at(name)
        return (found.fields[name] or {})[index]
    end
    local image = at("image")
    local studio = objects_of(if only then { name = (found.objects.studio or {}).name } else nil)
    return {
        title = at("title"),
        code = at("code"),
        details = at("details"),
        director = at("director"),
        date = valid_date(at("date")),
        duration_ms = length_of(at("duration")),
        urls = urls_of(found, index, only),
        image = if image then absolute(image, found.page) else nil,
        studio = studio[1],
        performers = objects_of(if only then found.objects.performers else nil),
        tags = objects_of(if only then found.objects.tags else nil),
    }
end

local function performer_of(found, index, only)
    local function at(name)
        return (found.fields[name] or {})[index]
    end
    local image = at("image")
    return {
        name = at("name") or "",
        disambiguation = at("disambiguation"),
        aliases = list(names(at("aliases"))),
        gender = gender_of(at("gender")),
        birthdate = valid_date(at("birthdate")),
        country = at("country"),
        details = at("details"),
        urls = urls_of(found, index, only),
        image = if image then absolute(image, found.page) else nil,
        tags = objects_of(if only then found.objects.tags else nil),
    }
end

-- A text of the JSON that a script wrote.
local function json_text(value, key)
    local text = if type(value) == "table" then value[key] else nil
    return if type(text) == "number" then tostring(text) else filled(text)
end

local function json_urls(value)
    local urls = if type(value.urls) == "table" then texts(value.urls) else {}
    table.insert(urls, json_text(value, "url"))
    return without_repeats(urls)
end

local function json_aliases(value)
    local aliases = value.aliases
    return list(if type(aliases) == "string" then names(aliases) else texts(aliases))
end

-- A named object of JSON: { "name": … }, or a plain name.
local function json_object(value)
    if type(value) == "string" then
        return { name = trim(value), aliases = list({}) }
    end
    local name = json_text(value, "name")
    if not name then
        return nil
    end
    return {
        name = name,
        disambiguation = json_text(value, "disambiguation"),
        aliases = json_aliases(value),
    }
end

local function json_objects(values)
    local found = {}
    for _, value in if type(values) == "table" then values else {} do
        table.insert(found, json_object(value))
    end
    return list(found)
end

local function json_image(value)
    return json_text(value, "image") or texts(value.images)[1]
end

local function scene_of_json(value)
    return {
        title = json_text(value, "title"),
        code = json_text(value, "code"),
        details = json_text(value, "details"),
        director = json_text(value, "director"),
        date = valid_date(json_text(value, "date")),
        duration_ms = length_of(json_text(value, "duration")),
        urls = json_urls(value),
        image = json_image(value),
        studio = json_object(value.studio),
        performers = json_objects(value.performers),
        tags = json_objects(value.tags),
    }
end

local function performer_of_json(value)
    return {
        name = json_text(value, "name") or "",
        disambiguation = json_text(value, "disambiguation"),
        aliases = json_aliases(value),
        gender = gender_of(json_text(value, "gender")),
        birthdate = valid_date(json_text(value, "birthdate")),
        country = json_text(value, "country"),
        details = json_text(value, "details"),
        urls = json_urls(value),
        image = json_image(value),
        tags = json_objects(value.tags),
    }
end

-- Actions -------------------------------------------------------------------------------------

-- The address an action fetches: its own with the values put in, each through its rewrites, or
-- the one that was asked about when it has none. A value is { placeholder, text }.
local function address_of(action, values, asked)
    if not action.address then
        return asked or fail("the scraper cannot be used: an action has no queryURL")
    end
    local address = action.address
    for _, value in values do
        local name, text = value[1], value[2]
        local placeholder = `\{{name}}`
        if contains(address, placeholder) then
            if not filled(text) then
                fail(`the scraper needs {if name == "" then "a search text" else name}`)
            end
            address =
                replace_all(address, placeholder, apply_replaces(text, action.replaces[name] or {}))
        end
    end
    return address
end

local function run_script(action, folder, input)
    if not arcus.settings.scripts then
        fail("this scraper runs a script, which is turned off in the settings")
    end
    local program = action.script[1]
    local tried = if program == "python" or program == "python3"
        then { "python3", "python" }
        else { program }
    for _, candidate in tried do
        local command = table.clone(action.script)
        command[1] = candidate
        local answer, reason = try(arcus.program.run, {
            command = command,
            folder = folder,
            input = arcus.json.encode(input),
            timeout = 120,
        })
        if reason then
            fail(`the script failed: {reason}`)
        elseif answer then
            if answer.code ~= 0 then
                local last
                for line in answer.log:gmatch("[^\r\n]+") do
                    last = filled(line) or last
                end
                fail(`the script failed: {last or answer.code}`)
            elseif not filled(answer.output) then
                return nil
            end
            local value, wrong = try(arcus.json.decode, trim(answer.output))
            if wrong then
                fail(`the script wrote no JSON: {wrong}`)
            end
            return value
        end
        program = candidate
    end
    return fail(`the program “{program}” is not installed`)
end

-- Runs an action. Gives what a page says, or the JSON of a script as { json = … }.
local function run(scraper, action, want, question)
    if action.kind == "script" then
        return { json = run_script(action, scraper.folder, question.input) }
    end
    local address = address_of(action, question.values, question.asked)
    local mapping = scraper.definition[action.kind][action.scraper]
    if not mapping then
        fail(`the scraper cannot be used: there is no scraper “{action.scraper}”`)
    elseif not mapping[want] then
        fail(`the scraper cannot be used: the scraper “{action.scraper}” reads no such object`)
    end
    return read_page(mapping[want], document_at(address, scraper, action.kind), {
        scraper = scraper,
        kind = action.kind,
        common = mapping.common,
        asked = question.asked or address,
        page = address,
    })
end

local MAKE = {
    scene = { page = scene_of, json = scene_of_json, count = "title" },
    performer = { page = performer_of, json = performer_of_json, count = "name" },
}

-- What a script wrote as a list.
local function json_list(value)
    if value == nil then
        return {}
    elseif type(value) == "table" and next(value) == nil then
        return {}
    end
    return if type(value) == "table" and value[1] ~= nil then value else { value }
end

local function says_nothing(object)
    if (object.name or "") ~= "" then
        return false
    end
    for key, value in object do
        if value ~= "" and not (type(value) == "table" and next(value) == nil) then
            return false
        end
    end
    return true
end

-- The one object that an action finds, or nil.
local function one(scraper, action, want, question)
    local found = run(scraper, action, want, question)
    local object
    if found.page then
        object = if found.empty then nil else MAKE[want].page(found, 1, true)
    else
        local value = json_list(found.json)[1]
        object = if type(value) == "table" then MAKE[want].json(value) else nil
    end
    if not object or says_nothing(object) or (want == "performer" and object.name == "") then
        return nil
    end
    return object
end

local function many(scraper, action, want, term)
    if not action then
        fail(`{scraper.definition.name} does not search {want}s`)
    end
    local found = run(scraper, action, want, {
        values = { { "", arcus.url.encode(trim(term)) } },
        input = { name = term },
    })
    local objects = {}
    if found.page then
        local count = math.min(#(found.fields[MAKE[want].count] or {}), MAX_RESULTS)
        for index = 1, count do
            table.insert(objects, MAKE[want].page(found, index, count == 1))
        end
    else
        for index, value in json_list(found.json) do
            local object = if type(value) == "table" then MAKE[want].json(value) else nil
            if index <= MAX_RESULTS and object and object.name ~= "" then
                table.insert(objects, object)
            end
        end
    end
    return list(objects)
end

-- The first action whose patterns an address contains.
local function action_for(actions, url)
    for _, entry in actions do
        for _, pattern in entry.patterns do
            if contains(url, pattern) then
                return entry.action
            end
        end
    end
    return nil
end

local function by_url(scraper, want, url)
    local action = action_for(scraper.definition[`{want}ByURL`], url)
    if not action then
        fail(`{scraper.definition.name} does not read this address`)
    end
    local object = one(scraper, action, want, {
        values = { { "url", url } },
        asked = url,
        input = { url = url },
    })
    if object and #object.urls == 0 then
        object.urls = list({ url })
    end
    return object
end

-- Everything about a result of a search: asked with the scraper's action for it, else read from
-- its address. A result that neither works for is given back as it is.
local function by_result(scraper, want, action, found, input)
    local url = (found.urls or {})[1]
    if action then
        return one(scraper, action, want, {
            values = { { "url", url }, { "title", found.title }, { "name", found.name } },
            asked = url,
            input = input,
        })
    elseif url and action_for(scraper.definition[`{want}ByURL`], url) then
        return by_url(scraper, want, url)
    end
    return found
end

-- The scrapers --------------------------------------------------------------------------------

-- The YAML files in the plugin's folder, in the order of their paths, each with its folder.
local function definition_files()
    local found = {}
    local function look(folder, shown, depth)
        for _, entry in files.list(folder) do
            local path = files.join(folder, entry.name)
            if starts_with(entry.name, ".") then
                continue
            elseif entry.kind == "folder" then
                if depth < MAX_DEPTH then
                    look(path, `{shown}{entry.name}/`, depth + 1)
                end
            else
                local id = entry.name:match("^(.+)%.ya?ml$")
                if id then
                    table.insert(found, { id = id, path = path, folder = folder, shown = shown .. entry.name })
                end
            end
        end
    end
    look(files.own(), "", 0)
    -- Folder by folder: "a/x" goes before "a-b/x".
    table.sort(found, function(a, b)
        return a.shown:gsub("/", "\0") < b.shown:gsub("/", "\0")
    end)
    return found
end

local function load(file)
    local yaml = files.read(file.path)
    if not yaml then
        fail("the file is gone")
    end
    return { definition = read_definition(yaml), folder = file.folder }
end

-- The scraper with an id: the first file of that name that can be used, as in the list.
local function scraper_of(question)
    local reason = "the scraper is gone"
    for _, file in definition_files() do
        if file.id == question.source then
            local scraper, wrong = try(load, file)
            if scraper then
                return scraper
            end
            reason = `the scraper cannot be used: {wrong}`
        end
    end
    return fail(reason)
end

local function patterns_of(actions)
    local patterns = {}
    for _, entry in actions do
        table.move(entry.patterns, 1, #entry.patterns, #patterns + 1, patterns)
    end
    return list(patterns)
end

local function source_of(file, definition)
    local can = {}
    local function add(ability, able)
        if able then
            table.insert(can, ability)
        end
    end
    add("scene_by_url", #definition.sceneByURL > 0)
    add("search_scenes", definition.sceneByName)
    add("scene_by_result", definition.sceneByName)
    add("look_up_scene", definition.sceneByFragment)
    add("performer_by_url", #definition.performerByURL > 0)
    add("search_performers", definition.performerByName)
    add("performer_by_result", definition.performerByName)
    return {
        id = file.id,
        name = definition.name,
        can = list(can),
        reads = {
            scenes = patterns_of(definition.sceneByURL),
            performers = patterns_of(definition.performerByURL),
        },
        notes = list(definition.notes),
    }
end

function scrapers()
    local sources, problems, known = {}, {}, {}
    for _, file in definition_files() do
        local scraper, reason = try(load, file)
        if scraper and known[file.id] then
            scraper, reason = nil, `another scraper is called “{file.id}” already`
        end
        if scraper then
            known[file.id] = true
            table.insert(sources, source_of(file, scraper.definition))
        else
            table.insert(problems, { id = `file/{file.shown}`, name = file.shown, problem = reason })
        end
    end
    table.sort(sources, function(a, b)
        local first, second = a.name:lower(), b.name:lower()
        return if first == second then a.id < b.id else first < second
    end)
    table.move(problems, 1, #problems, #sources + 1, sources)
    return list(sources)
end

function scene_by_url(question)
    return by_url(scraper_of(question), "scene", question.url)
end

function search_scenes(question)
    local scraper = scraper_of(question)
    return many(scraper, scraper.definition.sceneByName, "scene", question.term)
end

function scene_by_result(question)
    local scraper, found = scraper_of(question), question.scene
    return by_result(scraper, "scene", scraper.definition.sceneByQueryFragment, found, {
        title = found.title,
        code = found.code,
        details = found.details,
        director = found.director,
        date = found.date,
        url = (found.urls or {})[1],
        urls = list(found.urls or {}),
        image = found.image,
    })
end

function look_up_scene(question)
    local scraper, scene = scraper_of(question), question.scene
    local action = scraper.definition.sceneByFragment
    if not action then
        fail(`{scraper.definition.name} does not look scenes up`)
    end
    local url = (scene.urls or {})[1]
    return one(scraper, action, "scene", {
        values = {
            { "checksum", scene.md5 },
            { "oshash", scene.oshash },
            { "phash", scene.phash },
            { "filename", if scene.path then scene.path:match("[^/\\]+$") else nil },
            { "title", scene.title },
            { "url", url },
        },
        asked = url,
        input = {
            title = scene.title,
            code = scene.code,
            details = scene.details,
            director = scene.director,
            date = scene.date,
            url = url,
            urls = list(scene.urls or {}),
            files = list(if scene.path then { { path = scene.path } } else {}),
        },
    })
end

function performer_by_url(question)
    return by_url(scraper_of(question), "performer", question.url)
end

function search_performers(question)
    local scraper = scraper_of(question)
    return many(scraper, scraper.definition.performerByName, "performer", question.term)
end

function performer_by_result(question)
    local scraper, found = scraper_of(question), question.performer
    return by_result(scraper, "performer", scraper.definition.performerByFragment, found, {
        name = found.name,
        disambiguation = found.disambiguation,
        url = (found.urls or {})[1],
        urls = list(found.urls or {}),
    })
end

-- Packages ------------------------------------------------------------------------------------
--
-- A package source is an index in YAML: a list of packages with `id`, `name`, `version`, `date`,
-- `path` of the zip archive, its `sha256`, and the ids it `requires`. A package goes into a
-- folder of its own. A hidden file there says what it was, so that only packages are updated and
-- removed, never what the user put beside them.

local PACKAGE_FILE = ".package.json"

local function own_path(name)
    return files.join(files.own(), name)
end

-- Whether an id can be the name of a folder.
local function is_package_id(id)
    return type(id) == "string" and #id <= 100 and id:match("^[%w_-][%w_.-]*$") ~= nil
end

function origins()
    local found = {}
    for _, origin in arcus.settings.origins or {} do
        local address = filled(origin.address)
        if address then
            table.insert(found, { id = address, name = filled(origin.name) or address })
        end
    end
    return list(found)
end

function installed()
    local found = {}
    for _, entry in files.list(files.own()) do
        if entry.kind == "folder" and not starts_with(entry.name, ".") then
            local text = files.read(files.join(own_path(entry.name), PACKAGE_FILE))
            local package = if text then try(arcus.json.decode, text) else nil
            if type(package) == "table" and is_package_id(package.id) then
                table.insert(found, {
                    id = package.id,
                    name = package.name or "",
                    version = package.version or "",
                    date = package.date or "",
                    origin = package.source or "",
                })
            end
        end
    end
    table.sort(found, function(a, b)
        return a.id:lower() < b.id:lower()
    end)
    return list(found)
end

-- Refuses an address that is neither in the settings nor that of an installed package.
local function check_origin(address)
    for _, origin in origins() do
        if origin.id == address then
            return
        end
    end
    for _, package in installed() do
        if package.origin == address then
            return
        end
    end
    fail("that is not one of the package sources")
end

local function read_index(address)
    check_origin(address)
    local index, reason = try(arcus.yaml.decode, fetch(address), { texts = true })
    if reason then
        fail(`the package source cannot be read: {reason}`)
    end
    local packages = {}
    for _, entry in if type(index) == "table" then index else {} do
        if type(entry) == "table" and is_package_id(entry.id) and filled(entry.path) then
            table.insert(packages, {
                id = entry.id,
                name = text_of(entry.name) or "",
                version = text_of(entry.version) or "",
                date = text_of(entry.date) or "",
                path = trim(entry.path),
                sha256 = trim(text_of(entry.sha256) or ""):lower(),
                requires = list(texts(entry.requires)),
            })
        end
    end
    table.sort(packages, function(a, b)
        local first, second = a.name:lower(), b.name:lower()
        return if first == second then a.id < b.id else first < second
    end)
    return packages
end

function offered(question)
    local packages = {}
    for _, package in read_index(question.origin) do
        table.insert(packages, {
            id = package.id,
            name = package.name,
            version = package.version,
            date = package.date,
            requires = package.requires,
        })
    end
    return list(packages)
end

-- The packages with some ids and every package they need, those needed first. One that needs
-- itself, directly or through others, is there once.
local function with_needed(packages, ids)
    local by_id, order, seen = {}, {}, {}
    for _, package in packages do
        by_id[package.id] = package
    end
    local function add(id)
        if seen[id] then
            return
        end
        seen[id] = true
        local package = by_id[id] or fail(`the source has no package “{id}”`)
        for _, needed in package.requires do
            add(needed)
        end
        table.insert(order, package)
    end
    for _, id in ids do
        add(id)
    end
    return order
end

-- Unpacks an archive beside the package's folder first, so that a broken one changes nothing.
local function put(package, archive, origin)
    local beside = own_path(`.installing-{package.id}`)
    files.remove(beside)
    local _, reason = try(files.unpack, archive, beside)
    if reason then
        files.remove(beside)
        fail(`the archive of “{package.id}” cannot be used: {reason}`)
    end
    files.write(
        files.join(beside, PACKAGE_FILE),
        arcus.json.encode({
            id = package.id,
            name = package.name,
            version = package.version,
            date = package.date,
            source = origin,
        })
    )
    files.rename(beside, own_path(package.id))
end

function install(question)
    local origin = question.origin
    local packages = with_needed(read_index(origin), question.ids)
    local done = {}
    for index, package in packages do
        arcus.progress(index - 1, #packages, package.name)
        local archive = fetch(absolute(package.path, origin))
        if package.sha256 ~= "" and arcus.hash.sha256(archive) ~= package.sha256 then
            fail(`the archive of “{package.id}” does not match its checksum`)
        end
        put(package, archive, origin)
        table.insert(done, package.id)
    end
    return list(done)
end

function remove(question)
    local id = question.id
    if not is_package_id(id) or not files.read(files.join(own_path(id), PACKAGE_FILE)) then
        fail(`no package “{id}” is installed`)
    end
    files.remove(own_path(id))
end
