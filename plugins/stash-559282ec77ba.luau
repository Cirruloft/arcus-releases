-- Stash: imports its library, and brings changes of the library back to it.
--
-- The import reads the files of Stash: which tables and columns of its database hold what, and
-- where its pictures and generated files lie. Rows are read whole, so a column the script does
-- not know (a newer Stash) stays in the object's own fields instead of breaking the import.
-- Changes go through the GraphQL API of Stash, which has to run for that.

-- The import ---------------------------------------------------------------------------------

local DATABASE = "stash-go.sqlite"

-- The schema versions of Stash the import has been checked with.
local OLDEST, NEWEST = 70, 89

-- How many objects are read at a time.
local PART = 500

local function database_at(path)
    local kind = arcus.files.kind(path)
    if kind == "folder" then
        path = arcus.files.join(path, DATABASE)
        kind = arcus.files.kind(path)
    end
    if kind ~= "file" then
        error("There is no Stash database here", 0)
    end
    return path
end

local function open(path)
    local file = database_at(path)
    local opened, db = pcall(arcus.sqlite.open, file)
    if not opened then
        error("This is not a Stash database", 0)
    end
    local read, versions = pcall(db.rows, db, "SELECT max(version) AS version FROM schema_migrations")
    if not read or not versions[1].version then
        error("This is not a Stash database", 0)
    end
    local version = versions[1].version
    if version < OLDEST or version > NEWEST then
        arcus.log.error(
            `the database has version {version}; the import reads {OLDEST} to {NEWEST}`
        )
        error("This version of Stash is not supported", 0)
    end
    return db, file
end

local function count(db, name)
    return db:rows(`SELECT count(*) AS number FROM {name}`)[1].number
end

function look(question)
    local db = open(question.path)
    return { name = "Stash", scenes = count(db, "scenes") }
end

-- The value of a top-level key in a YAML file with plain "key: value" lines.
local function setting(config, key)
    for line in string.gmatch(config, "[^\r\n]+") do
        local value = string.match(line, `^{key}:%s*(.-)%s*$`)
        if value then
            value = string.gsub(value, "^[\"']+", "")
            value = string.gsub(value, "[\"']+$", "")
            if value ~= "" then
                return value
            end
        end
    end
    return nil
end

local function is_absolute(path)
    return string.match(path, "^[/\\]") ~= nil or string.match(path, "^%a:[/\\]") ~= nil
end

-- One of the folders of Stash: the one of the plugin's settings, the one Stash's own settings
-- name when it is there, or `name` beside the database.
local function folder(root, chosen, named, name, problem)
    if (chosen or "") ~= "" then
        return chosen
    end
    local beside = arcus.files.join(root, name)
    if not named then
        return beside
    end
    local path = if is_absolute(named) then named else arcus.files.join(root, named)
    if arcus.files.allowed(path) then
        return if arcus.files.kind(path) == "folder" then path else beside
    end
    if arcus.files.kind(beside) == "folder" then
        return beside
    end
    error(problem, 0)
end

local function folders(file)
    local root = arcus.files.parent(file)
    local config = arcus.files.read(arcus.files.join(root, "config.yml")) or ""
    local in_database = setting(config, "blobs_storage") == "DATABASE"
    return {
        blobs = folder(
            root,
            arcus.settings.blobs,
            if in_database then nil else setting(config, "blobs_path"),
            "blobs",
            "The pictures of Stash are elsewhere. Choose their folder in the settings of the plugin"
        ),
        generated = folder(
            root,
            arcus.settings.generated,
            setting(config, "generated"),
            "generated",
            "The generated files of Stash are elsewhere. Choose their folder in the settings of the plugin"
        ),
    }
end

local function text(value)
    return if type(value) == "string" then value else ""
end

local function whole(value)
    return if type(value) == "number" and value == math.floor(value) then value else nil
end

local function time(value)
    return if type(value) == "string" then arcus.time.parse(value) else nil
end

local function milliseconds(seconds)
    return if type(seconds) == "number" then seconds * 1000 else nil
end

local function set(list)
    local keys = {}
    for _, key in list do
        keys[key] = true
    end
    return keys
end

-- Columns that are not an object's own data, or that have a field of their own everywhere.
local COMMON = set({
    "id",
    "name",
    "created_at",
    "updated_at",
    "rating",
    "image_blob",
    "front_image_blob",
    "back_image_blob",
    "cover_blob",
})

local OWN = {
    tag = set({ "description", "favorite" }),
    studio = set({ "parent_id", "details" }),
    performer = set({
        "disambiguation",
        "gender",
        "birthdate",
        "country",
        "details",
        "favorite",
    }),
    group = set({ "description", "date", "studio_id", "duration", "aliases" }),
    scene = set({
        "title",
        "details",
        "date",
        "studio_id",
        "organized",
        "code",
        "director",
        "resume_time",
        "play_duration",
    }),
}

-- The columns the library has no field for, with the custom fields Stash keeps itself.
local function custom(kind, row, fields)
    local map = fields or {}
    for column, value in row do
        local known = COMMON[column] or OWN[kind][column] or string.match(column, "_precision$")
        local bytes = type(value) == "string" and not utf8.len(value)
        if not known and not bytes and value ~= "" and map[column] == nil then
            map[column] = value
        end
    end
    return map
end

-- What a reading has at hand.
type Source = { db: any, file: string, tables: { [string]: boolean }, folders: any }

local function pictures(source, checksum)
    if text(checksum) == "" then
        return nil
    end
    local places = {
        {
            database = source.file,
            sql = "SELECT blob FROM blobs WHERE checksum = ?1",
            params = { checksum },
        },
    }
    if not source.tables.blobs then
        places = {}
    end
    if string.match(checksum, "^%w%w%w%w%w*$") then
        local path = source.folders.blobs
        for _, part in { string.sub(checksum, 1, 2), string.sub(checksum, 3, 4), checksum } do
            path = arcus.files.join(path, part)
        end
        table.insert(places, { file = path })
    end
    return places
end

-- The rows of `sql` by the object they belong to, for the objects between two ids. A table that
-- this Stash does not have gives nothing.
local function grouped(source, name, sql, from, to, value)
    local groups = {}
    if source.tables[name] then
        for _, row in source.db:rows(sql, { from, to }) do
            local list = groups[row.owner]
            if not list then
                list = {}
                groups[row.owner] = list
            end
            table.insert(list, value(row))
        end
    end
    return groups
end

local function value_of(row)
    return row.value
end

-- Calls `each` with some objects of a kind at a time: their rows, and what belongs to them by
-- their id.
local function in_parts(source, kind, name, each)
    local last = -1
    while true do
        local rows = source.db:rows(
            `SELECT * FROM "{name}" WHERE id > ?1 ORDER BY id LIMIT {PART}`,
            { last }
        )
        if #rows == 0 then
            return
        end
        local from, to = last, rows[#rows].id
        local function belonging(other, columns, value, order)
            local key = `{kind}_id`
            return grouped(
                source,
                other,
                `SELECT {key} AS owner, {columns} FROM {other} \
                 WHERE {key} > ?1 AND {key} <= ?2 {order or ""}`,
                from,
                to,
                value or value_of
            )
        end
        each(rows, belonging, from, to)
        last = to
    end
end

local function field_of(row)
    return row
end

local function fields_of(list)
    if not list then
        return nil
    end
    local map = {}
    for _, row in list do
        map[row.field] = row.value
    end
    return map
end

-- What tags, studios, performers, groups and scenes have in common.
local function commons(kind, belonging)
    local plural = `{kind}s`
    local aliases = belonging(`{kind}_aliases`, "alias AS value")
    local urls = belonging(`{kind}_urls`, "url AS value", nil, `ORDER BY {kind}_id, position`)
    local external = belonging(`{kind}_stash_ids`, "endpoint, stash_id", function(row)
        return { source = row.endpoint, id = row.stash_id }
    end)
    local tags = belonging(`{plural}_tags`, "tag_id AS value")
    local own = belonging(`{kind}_custom_fields`, "field, value", field_of)
    return function(row)
        return {
            id = row.id,
            rating = whole(row.rating),
            aliases = aliases[row.id],
            urls = urls[row.id],
            external_ids = external[row.id],
            tags = tags[row.id],
            custom = custom(kind, row, fields_of(own[row.id])),
            created_at = time(row.created_at),
            updated_at = time(row.updated_at),
        }
    end
end

local function split(names)
    local list = {}
    for name in string.gmatch(text(names), "[^,;]+") do
        table.insert(list, name)
    end
    return list
end

local function one(value)
    return if value then { value } else nil
end

-- What each kind has beside that.
local FILL = {
    tag = function(source, object, row, parents)
        object.details = text(row.description)
        object.favorite = row.favorite == 1
        object.parents = parents[row.id]
        object.picture = pictures(source, row.image_blob)
    end,
    studio = function(source, object, row)
        object.details = text(row.details)
        object.parents = one(row.parent_id)
        object.picture = pictures(source, row.image_blob)
    end,
    performer = function(source, object, row)
        object.disambiguation = text(row.disambiguation)
        object.gender = text(row.gender)
        object.birthdate = text(row.birthdate)
        object.country = text(row.country)
        object.details = text(row.details)
        object.favorite = row.favorite == 1
        object.picture = pictures(source, row.image_blob)
    end,
    group = function(source, object, row)
        object.details = text(row.description)
        object.date = text(row.date)
        object.duration_ms = milliseconds(row.duration)
        object.studio = row.studio_id
        object.aliases = split(row.aliases)
        object.picture = pictures(source, row.front_image_blob)
        object.back_picture = pictures(source, row.back_image_blob)
    end,
}

local function read_objects(source, kind, advance)
    in_parts(source, kind, `{kind}s`, function(rows, belonging, from, to)
        local common = commons(kind, belonging)
        local parents = if kind == "tag"
            then grouped(
                source,
                "tags_relations",
                `SELECT child_id AS owner, parent_id AS value FROM tags_relations \
                 WHERE child_id > ?1 AND child_id <= ?2`,
                from,
                to,
                value_of
            )
            else {}
        local objects = {}
        for _, row in rows do
            local object = common(row)
            object.name = text(row.name)
            FILL[kind](source, object, row, parents)
            table.insert(objects, object)
        end
        arcus.import.add(`{kind}s`, objects)
        advance(#rows)
    end)
end

local FILES = [[
SELECT sf.scene_id AS owner, folders.path AS folder, files.basename AS name,
       (SELECT fingerprint FROM files_fingerprints
        WHERE file_id = files.id AND type = 'oshash') AS oshash,
       -- Stash keeps the 64 bits as a signed number.
       (SELECT CASE typeof(fingerprint) WHEN 'integer' THEN printf('%x', fingerprint)
                                        WHEN 'text' THEN lower(fingerprint) END
        FROM files_fingerprints WHERE file_id = files.id AND type = 'phash') AS phash,
       (SELECT CAST(fingerprint AS TEXT) FROM files_fingerprints
        WHERE file_id = files.id AND type = 'md5') AS md5
FROM scenes_files sf
JOIN files ON files.id = sf.file_id
JOIN folders ON folders.id = files.parent_folder_id
WHERE sf.scene_id > ?1 AND sf.scene_id <= ?2
ORDER BY sf.scene_id, sf."primary" DESC, files.id]]

-- What Stash generated for a scene lies under the hash of its primary file: the oshash or the
-- MD5, as Stash's setting for names chose.
local function made(source, file)
    local list = {}
    for _, name in { file.oshash or "", file.md5 or "" } do
        if string.match(name, "^%w+$") then
            local vtt = arcus.files.join(source.folders.generated, "vtt")
            local shots = arcus.files.join(source.folders.generated, "screenshots")
            table.insert(list, {
                sprite = arcus.files.join(vtt, `{name}_sprite.jpg`),
                cues = arcus.files.join(vtt, `{name}_thumbs.vtt`),
                preview = arcus.files.join(shots, `{name}.mp4`),
            })
        end
    end
    return list
end

local function read_scenes(source, advance)
    in_parts(source, "scene", "scenes", function(rows, belonging, from, to)
        local common = commons("scene", belonging)
        local performers = belonging("performers_scenes", "performer_id AS value")
        local groups = belonging("groups_scenes", "group_id, scene_index", function(row)
            return { id = row.group_id, position = whole(row.scene_index) }
        end)
        local views = belonging("scenes_view_dates", "view_date AS value")
        local o_dates = belonging("scenes_o_dates", "o_date AS value")
        local files = grouped(source, "scenes_files", FILES, from, to, field_of)
        local scenes = {}
        for _, row in rows do
            local scene = common(row)
            scene.title = text(row.title)
            scene.details = text(row.details)
            scene.date = text(row.date)
            scene.code = text(row.code)
            scene.director = text(row.director)
            scene.organized = row.organized == 1
            scene.studio = row.studio_id
            scene.performers = performers[row.id]
            scene.groups = groups[row.id]
            scene.custom.o_dates = o_dates[row.id]
            scene.watched_ms = milliseconds(row.play_duration)
            scene.resume_ms = milliseconds(row.resume_time)
            scene.picture = pictures(source, row.cover_blob)
            scene.views = {}
            for _, view in views[row.id] or {} do
                table.insert(scene.views, time(view))
            end
            scene.files = {}
            for _, file in files[row.id] or {} do
                table.insert(scene.files, {
                    path = arcus.files.join(file.folder, file.name),
                    oshash = file.oshash,
                    phash = file.phash,
                })
            end
            local primary = (files[row.id] or {})[1]
            scene.made = if primary then made(source, primary) else nil
            table.insert(scenes, scene)
        end
        arcus.import.add("scenes", scenes)
        advance(#rows)
    end)
end

local function read_markers(source, advance)
    in_parts(source, "scene_marker", "scene_markers", function(rows, belonging)
        local tags = belonging("scene_markers_tags", "tag_id AS value")
        local markers = {}
        for _, row in rows do
            if row.scene_id and row.primary_tag_id then
                table.insert(markers, {
                    id = row.id,
                    scene = row.scene_id,
                    primary_tag = row.primary_tag_id,
                    tags = tags[row.id],
                    title = text(row.title),
                    start_ms = milliseconds(row.seconds) or 0,
                    end_ms = milliseconds(row.end_seconds),
                    created_at = time(row.created_at),
                    updated_at = time(row.updated_at),
                })
            end
        end
        arcus.import.add("markers", markers)
        advance(#rows)
    end)
end

function read(question)
    local db, file = open(question.path)
    local tables = {}
    for _, row in db:rows("SELECT name FROM sqlite_master WHERE type IN ('table', 'view')") do
        tables[row.name] = true
    end
    local source: Source = { db = db, file = file, tables = tables, folders = folders(file) }
    local total, done = 0, 0
    for _, name in { "tags", "studios", "performers", "groups", "scenes", "scene_markers" } do
        total += count(db, name)
    end
    local function advance(number)
        done += number
        arcus.progress(done, total)
    end
    for _, kind in { "tag", "studio", "performer", "group" } do
        read_objects(source, kind, advance)
    end
    read_scenes(source, advance)
    read_markers(source, advance)
end

-- Sending changes ------------------------------------------------------------------------------

-- How many objects one request asks for.
local PAGE = 500

-- How long a request may take, in seconds. A page of a large library takes Stash some time.
local PATIENCE = 300

-- With more new files than this their folders are scanned instead of the files one by one.
local MAX_FILES = 500

local AWAY = "Stash does not answer. It may not be running"

local function address()
    local address = string.match(arcus.settings.address or "", "^%s*(.-)[%s/]*$")
    if address == "" then
        error("Stash has no address in the settings of the plugin", 0)
    end
    return address
end

local function request(options)
    local key = string.match(arcus.settings.key or "", "^%s*(.-)%s*$")
    options.headers = if key ~= "" then { ApiKey = key } else nil
    -- The key goes to nobody a redirect names.
    options.redirects = false
    options.timeout = PATIENCE
    return pcall(arcus.http.request, options)
end

-- Sends `query` and gives the data of the answer, or nil and what Stash has against it.
local function send(query, variables)
    local sent, answer = request({
        url = `{address()}/graphql`,
        method = "POST",
        json = { query = query, variables = variables },
    })
    if not sent then
        error(AWAY, 0)
    end
    -- Without a valid key Stash sends the browser to its page for signing in.
    if answer.status == 401 or (answer.status >= 300 and answer.status < 400) then
        error("Stash needs its API key. It is in the Stash settings under Security", 0)
    end
    local read, body = pcall(answer.json, answer)
    if not read or type(body) ~= "table" then
        error(AWAY, 0)
    end
    if body.errors and body.errors[1] then
        return nil, body.errors[1].message
    end
    return body.data or {}
end

local function ask(query, variables)
    local data, problem = send(query, variables)
    if not data then
        error(`Stash answered: {problem}`, 0)
    end
    return data
end

-- The names of the kinds in the API: the type, and its plural in lists.
local NAMES = {
    tag = { "Tag", "tags" },
    studio = { "Studio", "studios" },
    performer = { "Performer", "performers" },
    group = { "Group", "groups" },
    gallery = { "Gallery", "galleries" },
    scene = { "Scene", "scenes" },
    marker = { "SceneMarker", "scene_markers" },
    image = { "Image", "images" },
}

-- Where Stash keeps a field: its name when it is read, what is read of it when it is an object,
-- and its name when it is written, which is empty when that takes a request of its own.
type Place = { field: string, read: string, part: string, write: string }

local function place(field, read, part, write): Place
    return { field = field, read = read or field, part = part or "", write = write or read or field }
end

local DETAILS = place("details")
local STUDIO = place("studio", "studio", "{id}", "studio_id")
local RATING = place("rating", "rating100")
local EXTERNAL = place("external_ids", "stash_ids", "{endpoint stash_id}")
local TAGS = place("tags", "tags", "{id}", "tag_ids")
local PERFORMERS = place("performers", "performers", "{id}", "performer_ids")
local PICTURE = place("picture", "image_path", "", "image")

local MEDIA = {
    place("title"),
    DETAILS,
    place("date"),
    STUDIO,
    place("organized"),
    RATING,
    place("urls"),
    TAGS,
    PERFORMERS,
}

local PLACES: { [string]: { Place } } = {
    tag = {
        place("name"),
        place("details", "description"),
        place("favorite"),
        place("aliases"),
        EXTERNAL,
        place("parents", "parents", "{id}", "parent_ids"),
        PICTURE,
    },
    studio = {
        place("name"),
        DETAILS,
        RATING,
        place("aliases"),
        place("urls"),
        EXTERNAL,
        TAGS,
        place("parents", "parent_studio", "{id}", "parent_id"),
        PICTURE,
    },
    performer = {
        place("name"),
        place("disambiguation"),
        place("gender"),
        place("birthdate"),
        place("country"),
        DETAILS,
        place("favorite"),
        RATING,
        place("aliases", "alias_list"),
        place("urls"),
        EXTERNAL,
        TAGS,
        PICTURE,
    },
    group = {
        place("name"),
        place("details", "synopsis"),
        place("date"),
        STUDIO,
        place("duration"),
        RATING,
        place("aliases"),
        place("urls"),
        TAGS,
        place("picture", "front_image_path", "", "front_image"),
        place("back_picture", "back_image_path", "", "back_image"),
    },
    gallery = MEDIA,
    image = MEDIA,
    marker = {
        place("title"),
        place("scene", "scene", "{id}", "scene_id"),
        place("primary_tag", "primary_tag", "{id}", "primary_tag_id"),
        place("start", "seconds"),
        place("end", "end_seconds"),
        TAGS,
    },
    scene = {
        place("title"),
        place("code"),
        DETAILS,
        place("director"),
        place("date"),
        STUDIO,
        place("organized"),
        RATING,
        place("urls"),
        EXTERNAL,
        TAGS,
        PERFORMERS,
        place("groups", "groups", "{group{id} scene_index}"),
        place("galleries", "galleries", "{id}", "gallery_ids"),
        place("watched", "play_duration"),
        place("resume", "resume_time", "", ""),
        place("plays", "play_history", "", ""),
        place("picture", "paths", "{screenshot}", "cover_image"),
    },
}

-- What is read of the files of a kind.
local FILE_PARTS = {
    scene = 'files{path fingerprint(type:"oshash")}',
    gallery = "files{path} folder{path}",
    image = "visual_files{... on ImageFile{path} ... on VideoFile{path}}",
}

-- `name` as the API begins the names of what it does.
local function lowered(name)
    return string.lower(string.sub(name, 1, 1)) .. string.sub(name, 2)
end

-- The fields of `kind` that this Stash has; an older one lacks some.
local function known(kind)
    local name = NAMES[kind][1]
    local answer = ask(`\{ read: __type(name: "{name}") \{ names: fields \{ name } } \
        write: __type(name: "{name}UpdateInput") \{ names: inputFields \{ name } } }`)
    local function names(of)
        local list = {}
        for _, field in (of or {}).names or {} do
            table.insert(list, field.name)
        end
        return set(list)
    end
    local reads, writes = names(answer.read), names(answer.write)
    local fields = {}
    for _, place in PLACES[kind] do
        if reads[place.read] and (place.write == "" or writes[place.write]) then
            table.insert(fields, place.field)
        end
    end
    return fields
end

function connect()
    local version = ask("{ version { version } }").version
    if not version or not version.version then
        error(AWAY, 0)
    end
    local fields = {}
    for kind in NAMES do
        fields[kind] = known(kind)
    end
    local configuration =
        ask("{ configuration { general { stashes { path excludeVideo excludeImage } } } }").configuration
    local general = (configuration or {}).general or {}
    local folders = {}
    for _, stash in general.stashes or {} do
        local kinds = {}
        if not stash.excludeVideo then
            table.insert(kinds, "scene")
        end
        if not stash.excludeImage then
            table.insert(kinds, "gallery")
            table.insert(kinds, "image")
        end
        table.insert(folders, { path = stash.path, kinds = kinds })
    end
    return { address = address(), fields = fields, folders = folders, state = fields }
end

local function map(list, change)
    local changed = {}
    for _, entry in list or {} do
        local value = change(entry)
        if value ~= nil then
            table.insert(changed, value)
        end
    end
    return changed
end

local function id_of(object)
    return object.id
end

local function reference(object)
    return if object then object.id else nil
end

local function alias(name)
    name = string.match(name, "^%s*(.-)%s*$")
    return if name ~= "" then { key = arcus.text.lower(name), value = name } else nil
end

local function whole_milliseconds(seconds)
    return if seconds then math.round(seconds * 1000) else nil
end

local function some_milliseconds(seconds)
    local time = whole_milliseconds(seconds)
    return if time and time > 0 then time else nil
end

local function shown(picture)
    local address = if type(picture) == "table" then picture.screenshot else picture
    -- Stash draws something for objects without a picture and says so in the address.
    return if address and not string.find(address, "default=true", 1, true) then address else nil
end

-- How a value of Stash reads in the library, where the two differ.
local READ = {
    aliases = function(value, kind)
        return map(if kind == "group" then split(value) else value, alias)
    end,
    external_ids = function(value)
        return map(value, function(entry)
            return { key = entry.endpoint, value = entry.stash_id }
        end)
    end,
    parents = function(value, kind)
        return if kind == "studio" then map({ value }, id_of) else map(value, id_of)
    end,
    urls = function(value)
        return value or {}
    end,
    tags = function(value)
        return map(value, id_of)
    end,
    performers = function(value)
        return map(value, id_of)
    end,
    galleries = function(value)
        return map(value, id_of)
    end,
    groups = function(value)
        return map(value, function(entry)
            local at = entry.scene_index
            return { key = entry.group.id, value = if at then string.format("%d", at) else "" }
        end)
    end,
    plays = function(value)
        return map(value, function(play)
            local at = time(play)
            return if at then string.format("%d", at // 1000) else nil
        end)
    end,
    studio = reference,
    scene = reference,
    primary_tag = reference,
    favorite = function(value)
        return value == true
    end,
    organized = function(value)
        return value == true
    end,
    start = whole_milliseconds,
    ["end"] = whole_milliseconds,
    resume = some_milliseconds,
    watched = some_milliseconds,
    gender = function(value)
        return if value then string.lower(value) else nil
    end,
    picture = shown,
    back_picture = shown,
}

function list(question)
    local kind = question.kind
    local name, plural = NAMES[kind][1], NAMES[kind][2]
    local has = set(question.state[kind])
    local places, selected = {}, {}
    for _, place in PLACES[kind] do
        if has[place.field] then
            table.insert(places, place)
            table.insert(selected, place.read .. place.part)
        end
    end
    local find = if kind == "gallery" then "findGalleries" else `find{name}s`
    local answer = ask(
        `query($page: Int) \{ found: {find}(filter: \{page: $page, per_page: {PAGE}, \
             sort: "id", direction: ASC}) \{ \
             list: {plural} \{ id created_at updated_at {table.concat(selected, " ")} \
                 {FILE_PARTS[kind] or ""} } } }`,
        { page = question.page }
    )
    local found = (answer.found or {}).list or {}
    local objects = {}
    for _, object in found do
        local fields = {}
        for _, place in places do
            local value = object[place.read]
            local change = READ[place.field]
            fields[place.field] = if change then change(value, kind) else value
        end
        local paths, hashes = {}, {}
        for _, files in { object.files or {}, object.visual_files or {}, { object.folder } } do
            for _, file in files do
                table.insert(paths, file.path)
                if (file.fingerprint or "") ~= "" then
                    table.insert(hashes, file.fingerprint)
                end
            end
        end
        table.insert(objects, {
            id = object.id,
            created_at = time(object.created_at),
            updated_at = time(object.updated_at),
            fields = fields,
            paths = paths,
            hashes = hashes,
        })
    end
    return { objects = objects, more = #found == PAGE }
end

-- Lets Stash make a backup of its database.
function prepare()
    ask("mutation { backupDatabase(input: { download: false }) }")
end

local function keys(items)
    return map(items, function(item)
        return item.key
    end)
end

local function names_of(items)
    return map(items, function(item)
        return item.value
    end)
end

local function in_seconds(time)
    return if time then time / 1000 else nil
end

local function data_address(picture)
    return if picture then `data:{picture.type};base64,{picture.base64}` else nil
end

-- How a value of the library is written for Stash, where the two differ.
local WRITE = {
    aliases = function(value, kind)
        local names = names_of(value)
        return if kind == "group" then table.concat(names, ", ") else names
    end,
    parents = function(value, kind)
        local parents = keys(value)
        return if kind == "studio" then parents[#parents] else parents
    end,
    external_ids = function(value)
        return map(value, function(item)
            return { endpoint = item.key, stash_id = item.value }
        end)
    end,
    groups = function(value)
        return map(value, function(item)
            return { group_id = item.key, scene_index = tonumber(item.value) or arcus.json.null }
        end)
    end,
    gender = function(value)
        return if value then string.upper(value) else nil
    end,
    urls = keys,
    tags = keys,
    performers = keys,
    galleries = keys,
    start = in_seconds,
    ["end"] = in_seconds,
    watched = in_seconds,
    picture = data_address,
    back_picture = data_address,
}

local function written(kind, field, value)
    local change = WRITE[field]
    if change then
        value = change(value, kind)
    end
    if value == nil then
        return arcus.json.null
    end
    return if type(value) == "table" then arcus.json.list(value) else value
end

-- Makes an object with only what Stash insists on.
function create(question)
    local kind = question.kind
    local name = NAMES[kind][1]
    local needed = if kind == "marker"
        then set({ "title", "scene", "primary_tag", "start" })
        else set({ "name", "disambiguation" })
    local input = {}
    for _, place in PLACES[kind] do
        if needed[place.field] then
            local value = question.fields[place.field]
            input[place.write] = if value == nil then "" else written(kind, place.field, value)
        end
    end
    local data, problem = send(
        `mutation($input: {name}CreateInput!) \{ made: {lowered(name)}Create(input: $input) \{ id } }`,
        { input = input }
    )
    if not data then
        return { refused = problem }
    end
    if not data.made then
        return { refused = "nothing was made" }
    end
    return { id = data.made.id }
end

-- The fields that take a request of their own.
local APART = {
    resume = function(id, value)
        return send(
            "mutation($id: ID!, $at: Float) { sceneSaveActivity(id: $id, resume_time: $at) }",
            { id = id, at = in_seconds(value) or 0 }
        )
    end,
    plays = function(id, value)
        local times = map(value, function(play)
            return arcus.time.format(tonumber(play.key) * 1000)
        end)
        return send(
            `mutation($id: ID!, $times: [Timestamp!]) \{ \
                 sceneAddPlay(id: $id, times: $times) \{ count } }`,
            { id = id, times = arcus.json.list(times) }
        )
    end,
}

function update(question)
    local kind, id = question.kind, question.id
    local writes = {}
    for _, place in PLACES[kind] do
        writes[place.field] = place.write
    end
    local input = {}
    for _, change in question.changes do
        local apart = APART[change.field]
        if apart then
            local data, problem = apart(id, change.value)
            if not data then
                return { refused = problem }
            end
        elseif writes[change.field] then
            input[writes[change.field]] = written(kind, change.field, change.value)
        end
    end
    if next(input) == nil then
        return nil
    end
    input.id = id
    local name = NAMES[kind][1]
    local data, problem = send(
        `mutation($input: {name}UpdateInput!) \{ {lowered(name)}Update(input: $input) \{ id } }`,
        { input = input }
    )
    return if data then nil else { refused = problem }
end

-- Lets Stash look for files, and waits until it did.
function scan(question)
    local paths = question.files
    if #paths > MAX_FILES then
        local seen, parents = {}, {}
        for _, path in paths do
            local parent = string.match(path, "^(.*)[/\\]")
            if parent and not seen[parent] then
                seen[parent] = true
                table.insert(parents, parent)
            end
        end
        paths = parents
    end
    local job = ask("mutation($input: ScanMetadataInput!) { metadataScan(input: $input) }", {
        input = { paths = paths, scanGenerateCovers = true },
    }).metadataScan
    while true do
        local state = ask(
            "query($input: FindJobInput!) { findJob(input: $input) { status error } }",
            { input = { id = job } }
        ).findJob
        -- Stash forgets a job some time after it ended.
        if not state or state.status == "FINISHED" or state.status == "CANCELLED" then
            return
        end
        if state.status == "FAILED" then
            error(`Stash answered: {state.error or "the scan failed"}`, 0)
        end
        arcus.wait(1)
    end
end

-- The picture at an address Stash gave. Only the path of it is used, because the address may be
-- one that leads to Stash from elsewhere.
function picture(question)
    local path = string.match(question.address, "^%a[%w+.-]*://[^/]*(/.*)$")
    local host = string.match(address(), "^%a+://[^/]+")
    if not path or not host then
        return nil
    end
    local sent, answer = request({ url = host .. path })
    if not sent or answer.status < 200 or answer.status >= 300 then
        return nil
    end
    return arcus.base64.encode(answer.body)
end
