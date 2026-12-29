-- StashDB and other stash-box servers as sources of Arcus.
--
-- A stash-box server speaks GraphQL over HTTP. The script sends a few fixed queries written from
-- the server's public schema and reads only the fields the library keeps. The API key goes in
-- the header ApiKey.

-- How many scenes one fingerprint query asks about; servers refuse much larger batches.
local BATCH = 40

-- The hash kinds of the library that a server knows, and what it calls them.
local ALGORITHMS = { oshash = "OSHASH", md5 = "MD5", phash = "PHASH" }
local KINDS = { OSHASH = "oshash", MD5 = "md5", PHASH = "phash" }

local SCENE_FIELDS = [[
fragment SceneFields on Scene {
  id title code details director release_date duration
  urls { url }
  images { url }
  studio { id name }
  tags { id name }
  performers { as performer { id name disambiguation aliases } }
  fingerprints { hash algorithm submissions }
}]]

function servers()
    local list = {}
    for _, server in arcus.settings.servers or {} do
        local address = server.address or ""
        if address ~= "" and (server.key or "") ~= "" then
            local name = server.name or ""
            table.insert(list, {
                id = server.id,
                name = if name ~= "" then name else address,
                key = address,
            })
        end
    end
    return list
end

local function server_of(question)
    for _, server in arcus.settings.servers or {} do
        if server.id == question.source then
            return server
        end
    end
    error("the server is not in the settings", 0)
end

-- Sends a query and gives the data of the answer.
local function ask(question, query, variables)
    local server = server_of(question)
    local sent, answer = pcall(arcus.http.request, {
        url = server.address,
        method = "POST",
        headers = { ApiKey = server.key },
        json = { query = query, variables = variables },
    })
    if not sent then
        local reason = tostring(answer):match("^[^\n]*"):gsub("^runtime error: ", "")
        reason = reason:gsub("^the server did not answer: ", "")
        error(`the server could not be reached: {reason}`, 0)
    end
    if answer.status == 401 or answer.status == 403 then
        error("the server refused the API key", 0)
    end
    local read, body = pcall(function()
        return answer:json()
    end)
    if not read or type(body) ~= "table" then
        error(`the server could not be reached: status {answer.status}`, 0)
    end
    local problem = body.errors and body.errors[1]
    if problem then
        local message = tostring(problem.message)
        local lower = message:lower()
        if lower:find("not authorized", 1, true) or lower:find("unauthorized", 1, true) then
            error("the server refused the API key", 0)
        end
        error(`the server answered: {message}`, 0)
    end
    if answer.status < 200 or answer.status > 299 then
        error(`the server could not be reached: status {answer.status}`, 0)
    end
    if type(body.data) ~= "table" then
        error("the server answered: no data", 0)
    end
    return body.data
end

-- A text that says something, or nothing.
local function text(value)
    if type(value) == "string" and value:find("%S") then
        return value
    end
    return nil
end

local function addresses(list)
    local found = {}
    for _, entry in list or {} do
        table.insert(found, entry.url)
    end
    return found
end

local function first_address(list)
    return addresses(list)[1]
end

local function performer_in_scene(appearance)
    local performer = appearance.performer
    local aliases = {}
    for _, alias in performer.aliases or {} do
        table.insert(aliases, alias)
    end
    -- The name in the scene is one the performer is known by.
    local name = text(appearance["as"])
    if name and not table.find(aliases, name) then
        table.insert(aliases, name)
    end
    return {
        name = performer.name,
        remote_id = performer.id,
        disambiguation = text(performer.disambiguation),
        aliases = aliases,
    }
end

-- The address of a scene's page on the server.
local function page_of(question, id)
    local site = server_of(question).address:gsub("/+$", ""):gsub("/graphql$", "")
    return `{site}/scenes/{id}`
end

-- A scene of the server as Arcus takes it.
local function known(question, remote)
    local performers, tags, fingerprints = {}, {}, {}
    for _, appearance in remote.performers or {} do
        table.insert(performers, performer_in_scene(appearance))
    end
    for _, tag in remote.tags or {} do
        table.insert(tags, { name = tag.name, remote_id = tag.id })
    end
    for _, print in remote.fingerprints or {} do
        local kind = KINDS[print.algorithm]
        if kind then
            table.insert(fingerprints, {
                kind = kind,
                value = print.hash,
                submissions = print.submissions,
            })
        end
    end
    return {
        scene = {
            remote_id = remote.id,
            title = text(remote.title),
            code = text(remote.code),
            details = text(remote.details),
            director = text(remote.director),
            date = text(remote.release_date),
            duration_ms = if remote.duration then remote.duration * 1000 else nil,
            urls = addresses(remote.urls),
            image = first_address(remote.images),
            studio = if remote.studio
                then { name = remote.studio.name, remote_id = remote.studio.id }
                else nil,
            performers = performers,
            tags = tags,
        },
        fingerprints = fingerprints,
        page = page_of(question, remote.id),
    }
end

local function all_known(question, list)
    local found = {}
    for _, remote in list or {} do
        table.insert(found, known(question, remote))
    end
    return found
end

function scenes_by_fingerprints(question)
    local query = [[
query Match($fingerprints: [[FingerprintQueryInput!]!]!) {
  findScenesBySceneFingerprints(fingerprints: $fingerprints) { ...SceneFields }
}
]] .. SCENE_FIELDS
    -- A scene without a fingerprint the server knows is not asked about.
    local answers, asked, places = {}, {}, {}
    for index, scene in question.scenes do
        answers[index] = {}
        local prints = {}
        for _, print in scene.fingerprints do
            local algorithm = ALGORITHMS[print.kind]
            if algorithm then
                table.insert(prints, { hash = print.value, algorithm = algorithm })
            end
        end
        if #prints > 0 then
            table.insert(asked, prints)
            table.insert(places, index)
        end
    end
    for start = 1, #asked, BATCH do
        local batch = table.move(asked, start, math.min(start + BATCH - 1, #asked), 1, {})
        local data = ask(question, query, { fingerprints = batch })
        local lists = data.findScenesBySceneFingerprints or {}
        if #lists ~= #batch then
            error(`the server answered: {#lists} answers for {#batch} scenes`, 0)
        end
        for offset, list in lists do
            answers[places[start + offset - 1]] = all_known(question, list)
        end
    end
    return answers
end

function search_scenes(question)
    local data = ask(question, [[
query Search($term: String!, $limit: Int!) {
  searchScenes(term: $term, limit: $limit) { scenes { ...SceneFields } }
}
]] .. SCENE_FIELDS, { term = question.term, limit = math.clamp(question.limit, 1, 50) })
    local found = {}
    for _, one in all_known(question, data.searchScenes.scenes) do
        table.insert(found, one.scene)
    end
    return found
end

function scenes_of(question)
    local input = {
        page = question.page,
        per_page = question.per_page,
        sort = "DATE",
        direction = "DESC",
    }
    if question.studio then
        input.parentStudio = question.studio
    else
        input.performers = { value = question.performers, modifier = "INCLUDES" }
    end
    local data = ask(question, [[
query ScenesOf($input: SceneQueryInput!) {
  queryScenes(input: $input) { count scenes { ...SceneFields } }
}
]] .. SCENE_FIELDS, { input = input })
    return {
        total = data.queryScenes.count,
        scenes = all_known(question, data.queryScenes.scenes),
    }
end

local function named(list)
    local found = {}
    for _, one in list or {} do
        table.insert(found, { name = one.name, remote_id = one.id })
    end
    return found
end

function search_performers(question)
    local data = ask(question, [[
query Performers($term: String!) {
  searchPerformers(term: $term, limit: 10) { performers { id name } }
}]], { term = question.term })
    return named(data.searchPerformers.performers)
end

function search_studios(question)
    local data = ask(question, [[
query Studios($term: String!) {
  searchStudio(term: $term, limit: 10) { id name }
}]], { term = question.term })
    return named(data.searchStudio)
end

function performer(question)
    local id = question.id
    -- One that was merged into another is that other one. Two steps are enough: the server points
    -- straight at the one that stayed.
    for _ = 1, 2 do
        local found = ask(question, [[
query Performer($id: ID!) {
  findPerformer(id: $id) {
    id name disambiguation aliases gender birth_date country merged_into_id
    urls { url } images { url }
  }
}]], { id = id }).findPerformer
        if not found then
            return nil
        end
        if not found.merged_into_id then
            return {
                remote_id = found.id,
                name = found.name,
                disambiguation = found.disambiguation,
                aliases = found.aliases or {},
                gender = if found.gender then found.gender:lower() else nil,
                birthdate = found.birth_date,
                country = found.country,
                urls = addresses(found.urls),
                image = first_address(found.images),
            }
        end
        id = found.merged_into_id
    end
    return nil
end

function check(question)
    local me = ask(question, "query Me { me { name } }", nil).me
    if not (me and me.name) then
        error("the server refused the API key", 0)
    end
    return me.name
end
