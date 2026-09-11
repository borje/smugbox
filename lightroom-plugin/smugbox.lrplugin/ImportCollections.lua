--[[
One-shot migration: reads a JSON tree shaped like
scripts/smugmug_collections.json (collection sets / collections / smart
collections, produced from the old, now-defunct SmugMug publish service in a
legacy catalog by scripts/extract_smugmug_collections.py) and recreates the
same structure under this catalog's Smugbox publish service, matching photos
already in the catalog by absolute path.

Catalog-structure only: this never calls SmugboxAPI or PublishTask, so it
never uploads anything. Publishing the created collections afterward is a
normal Lightroom "Publish" action.

Safely re-runnable: at every level, a collection set / collection / smart
collection with a matching name under the same parent is reused rather than
duplicated. Existing smart collections are never touched (their rules are
left exactly as they are).

Any error anywhere in the walk is caught and shown to the user (Lightroom
does NOT do this by itself: an uncaught error inside catalog:withWriteAccessDo
just rolls back the transaction and dies silently, no dialog, nothing in this
plugin's own log).
]]

local LrApplication = import "LrApplication"
local LrBinding = import "LrBinding"
local LrDialogs = import "LrDialogs"
local LrFunctionContext = import "LrFunctionContext"
local LrProgressScope = import "LrProgressScope"
local LrTasks = import "LrTasks"
local LrView = import "LrView"

local json = require "dkjson"
local Util = require "Util"

local ImportCollections = {}

local bind = LrView.bind

local function findServices()
	return LrApplication.activeCatalog():getPublishServices(_PLUGIN.id)
end

local function countPhotoRefs(nodes)
	local total = 0
	for _, node in ipairs(nodes) do
		if type(node.photos) == "table" then
			total = total + #node.photos
		end
		if type(node.children) == "table" then
			total = total + countPhotoRefs(node.children)
		end
	end
	return total
end

-- Existing child of `container` (an LrPublishService or
-- LrPublishedCollectionSet) named `name`. wantSet picks collection sets vs.
-- plain/smart collections.
local function findChild(container, name, wantSet)
	if wantSet then
		for _, set in ipairs(container:getChildCollectionSets()) do
			if set:getName() == name then
				return set
			end
		end
		return nil
	end
	for _, collection in ipairs(container:getChildCollections()) do
		if collection:getName() == name then
			return collection
		end
	end
	return nil
end

local function smartSearchDesc(smartExpression)
	local descriptor = {}
	for _, rule in ipairs(smartExpression.rules or {}) do
		table.insert(descriptor, {
			criteria = rule.criteria,
			operation = rule.operation,
			value = rule.value,
			value2 = rule.value2,
		})
	end
	descriptor.combine = smartExpression.combine
	return descriptor
end

-- Recurses one JSON node into `container` (the current parent: the publish
-- service itself at the top level, or a collection set below that).
-- `service` is always the root LrPublishService, since collection/set/smart
-- collection creation must be called on it regardless of nesting depth.
-- Returns the running count of photo references processed, for the progress bar.
-- Lightroom forbids reading information (getChildCollections, getPhotos, ...)
-- back from something created earlier in the SAME catalog:withWriteAccessDo
-- call ("Can't get collection information after creating collection inside
-- the same withWriteAccessDo function"). So each creation gets its own small
-- transaction, matching the pattern PublishTask.resolveParent already uses:
-- reads unwrapped, each mutation in its own withWriteAccessDo. By the time a
-- created object is used again (as a parent, or read from), its transaction
-- has already completed.
local function walkNode(service, container, node, pathLabel, stats, progress, totalPhotoRefs, done)
	local label = pathLabel .. "/" .. tostring(node.name)
	-- nil parent means top-level for all three creation calls below (service:createX(name, parent, canReturnExisting)).
	local parentArg = (container == service) and nil or container
	local catalog = LrApplication.activeCatalog()

	if type(node.smart_expression) == "table" then
		local existing = findChild(container, node.name, false)
		if existing and existing:isSmartCollection() then
			stats.smartReused = stats.smartReused + 1
			log:infof("reused smart collection %s", label)
		else
			catalog:withWriteAccessDo("Smugbox: create smart collection", function()
				service:createPublishedSmartCollection(node.name, smartSearchDesc(node.smart_expression), parentArg, false)
			end)
			stats.smartCreated = stats.smartCreated + 1
			log:infof("created smart collection %s", label)
		end
		return done
	end

	if type(node.children) == "table" and #node.children > 0 then
		local set = findChild(container, node.name, true)
		if set then
			stats.setsReused = stats.setsReused + 1
			log:infof("reused collection set %s", label)
		else
			catalog:withWriteAccessDo("Smugbox: create collection set", function()
				set = service:createPublishedCollectionSet(node.name, parentArg, false)
			end)
			stats.setsCreated = stats.setsCreated + 1
			log:infof("created collection set %s", label)
		end
		for _, child in ipairs(node.children) do
			done = walkNode(service, set, child, label, stats, progress, totalPhotoRefs, done)
		end
		return done
	end

	-- Leaf plain collection.
	local collection = findChild(container, node.name, false)
	local isNew = false
	if collection and not collection:isSmartCollection() then
		stats.collectionsReused = stats.collectionsReused + 1
		log:infof("reused collection %s", label)
	else
		catalog:withWriteAccessDo("Smugbox: create collection", function()
			collection = service:createPublishedCollection(node.name, parentArg, false)
		end)
		isNew = true
		stats.collectionsCreated = stats.collectionsCreated + 1
		log:infof("created collection %s", label)
	end

	-- A freshly created collection has no photos yet - skip the read
	-- (would hit the same "can't read after create" restriction anyway).
	local existingUuids = {}
	if not isNew then
		for _, photo in ipairs(collection:getPhotos()) do
			existingUuids[photo:getRawMetadata("uuid")] = true
		end
	end

	local batch = {}
	for _, entry in ipairs(node.photos or {}) do
		local photo = catalog:findPhotoByPath(entry.path)
		if not photo then
			table.insert(stats.unresolved, { collectionPath = label, path = entry.path })
			stats.photosSkipped = stats.photosSkipped + 1
		elseif not existingUuids[photo:getRawMetadata("uuid")] then
			table.insert(batch, photo)
		end
		done = done + 1
		if totalPhotoRefs > 0 then
			progress:setPortionComplete(done, totalPhotoRefs)
		end
	end
	if #batch > 0 then
		catalog:withWriteAccessDo("Smugbox: add photos to collection", function()
			collection:addPhotos(batch)
		end)
		stats.photosAdded = stats.photosAdded + #batch
	end

	return done
end

local function summaryText(stats, reportPath)
	local lines = {
		string.format("Collection sets: %d created, %d reused", stats.setsCreated, stats.setsReused),
		string.format("Collections: %d created, %d reused", stats.collectionsCreated, stats.collectionsReused),
		string.format("Smart collections: %d created, %d reused", stats.smartCreated, stats.smartReused),
		string.format("Photos added: %d", stats.photosAdded),
	}
	if #stats.unresolved > 0 then
		table.insert(lines, string.format("%d photo(s) could not be matched - see %s", #stats.unresolved, tostring(reportPath)))
	end
	return table.concat(lines, "\n")
end

function ImportCollections.run(jsonPath, service, functionContext)
	local file, openErr = io.open(jsonPath, "r")
	if not file then
		LrDialogs.message("Smugbox: cannot read file", tostring(openErr), "critical")
		return
	end
	local text = file:read("*a")
	file:close()

	local root, _, decodeErr = json.decode(text)
	if decodeErr then
		LrDialogs.message("Smugbox: invalid JSON", tostring(decodeErr), "critical")
		return
	end

	local top = root and root.smugmug_publish_service
	if type(top) ~= "table" or type(top.children) ~= "table" then
		LrDialogs.message(
			"Smugbox: unexpected JSON shape",
			'Expected a top-level "smugmug_publish_service" object with a "children" array.',
			"critical"
		)
		return
	end

	local stats = {
		setsCreated = 0,
		setsReused = 0,
		collectionsCreated = 0,
		collectionsReused = 0,
		smartCreated = 0,
		smartReused = 0,
		photosAdded = 0,
		photosSkipped = 0,
		unresolved = {},
	}

	local totalPhotoRefs = countPhotoRefs(top.children)
	local progress = LrProgressScope({
		title = "Smugbox: importing collection tree",
		functionContext = functionContext,
	})

	local ok, err = LrTasks.pcall(function()
		local done = 0
		for _, child in ipairs(top.children) do
			done = walkNode(service, service, child, "", stats, progress, totalPhotoRefs, done)
		end
	end)

	progress:done()

	if not ok then
		log:errorf("import failed: %s", tostring(err))
		LrDialogs.message("Smugbox: import failed", tostring(err), "critical")
		return
	end

	local reportPath = nil
	if #stats.unresolved > 0 then
		reportPath = Util.timestampedReportPath("SmugboxImportUnresolved")
		local out = io.open(reportPath, "w")
		if out then
			for _, entry in ipairs(stats.unresolved) do
				out:write(entry.collectionPath .. ": " .. entry.path .. "\n")
			end
			out:close()
		end
	end

	log:infof("import finished: %s", summaryText(stats, reportPath):gsub("\n", "; "))
	LrDialogs.message("Smugbox: import finished", summaryText(stats, reportPath), "info")
end

function ImportCollections.showDialogAndRun()
	LrFunctionContext.postAsyncTaskWithContext("Smugbox: import collection tree", function(context)
		local ok, err = LrTasks.pcall(ImportCollections.showDialogAndRunInner, context)
		if not ok then
			log:errorf("Smugbox import dialog failed: %s", tostring(err))
			LrDialogs.message("Smugbox: unexpected error", tostring(err), "critical")
		end
	end)
end

function ImportCollections.showDialogAndRunInner(context)
	local services = findServices()
	if #services == 0 then
		LrDialogs.message(
			"Smugbox: no publish service configured",
			"Set up a Smugbox publish service first (Library > Publish Services > +) before importing.",
			"critical"
		)
		return
	end

	local props = LrBinding.makePropertyTable(context)
	props.jsonPath = nil
	props.jsonPathLabel = "(no file chosen)"
	props.serviceIndex = 1

	local f = LrView.osFactory()
	local rows = {
		bind_to_object = props,
		spacing = f:control_spacing(),
		f:row {
			f:static_text { title = "JSON file:", width_in_chars = 12 },
			f:static_text { title = bind "jsonPathLabel", fill_horizontal = 1, truncation = "middle" },
			f:push_button {
				title = "Choose...",
				action = function()
					local paths = LrDialogs.runOpenPanel({
						canChooseFiles = true,
						canChooseDirectories = false,
						allowsMultipleSelection = false,
						fileTypes = { "json" },
					})
					if paths and paths[1] then
						props.jsonPath = paths[1]
						props.jsonPathLabel = paths[1]
					end
				end,
			},
		},
	}

	if #services > 1 then
		local items = {}
		for i, service in ipairs(services) do
			table.insert(items, { title = service:getName(), value = i })
		end
		table.insert(rows, f:row {
			f:static_text { title = "Publish service:", width_in_chars = 12 },
			f:popup_menu { value = bind "serviceIndex", items = items, fill_horizontal = 1 },
		})
	end

	local result = LrDialogs.presentModalDialog({
		title = "Smugbox: Import collection tree from JSON",
		contents = f:column(rows),
		actionVerb = "Import",
	})

	if result ~= "ok" then
		return
	end
	if not props.jsonPath then
		LrDialogs.message("Smugbox", "Choose a JSON file first.", "critical")
		return
	end

	ImportCollections.run(props.jsonPath, services[props.serviceIndex] or services[1], context)
end

return ImportCollections
