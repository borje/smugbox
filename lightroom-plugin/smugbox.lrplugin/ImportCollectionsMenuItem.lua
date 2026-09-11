--[[
Library > Plug-in Extras entry point. Logic lives in ImportCollections.lua so
it stays readable/reviewable on its own, same split as
PublishServiceProvider.lua / PublishTask.lua.
]]

local ImportCollections = require "ImportCollections"

ImportCollections.showDialogAndRun()
