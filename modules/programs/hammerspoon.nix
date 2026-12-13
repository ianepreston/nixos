# macOS window tiling and alt+tab switching
_: {
  flake.modules.homeManager.hammerspoon = _: {
    home.file.".hammerspoon/init.lua".text = ''
      -- Hammerspoon config: window tiling (hyper+hjk), alt+tab window switching
      -- Workspace switching handled by native macOS Spaces (ctrl+number, ctrl+arrows).

      local configWatcher = hs.pathwatcher.new(os.getenv("HOME") .. "/.hammerspoon/", function(files)
        local doReload = false
        for _, file in pairs(files) do
          if file:sub(-4) == ".lua" then doReload = true end
        end
        if doReload then hs.reload() end
      end)
      configWatcher:start()

      ---------------------------------------------------------------------------
      -- Window tiling with hyper key (ctrl+alt+cmd+shift)
      ---------------------------------------------------------------------------

      hs.window.animationDuration = 0

      local hyper = {"ctrl", "alt", "cmd", "shift"}

      local function snapWindow(position)
        local win = hs.window.focusedWindow()
        if not win then return end
        local screen = win:screen():frame()

        if position == "left" then
          win:setFrame(hs.geometry.rect(screen.x, screen.y, screen.w / 2, screen.h))
        elseif position == "right" then
          win:setFrame(hs.geometry.rect(screen.x + screen.w / 2, screen.y, screen.w / 2, screen.h))
        elseif position == "maximize" then
          win:setFrame(screen)
        end
      end

      hs.hotkey.bind(hyper, "h", function() snapWindow("left") end)
      hs.hotkey.bind(hyper, "l", function() snapWindow("right") end)
      hs.hotkey.bind(hyper, "k", function() snapWindow("maximize") end)

      ---------------------------------------------------------------------------
      -- Alt+tab sequential window cycling (current Space only)
      ---------------------------------------------------------------------------
      local switcher = hs.window.switcher.new(
        hs.window.filter.new():setCurrentSpace(true):setDefaultFilter({})
      )
      switcher.ui.showTitles = true
      switcher.ui.showThumbnails = true
      switcher.ui.showSelectedThumbnail = false
      switcher.ui.textSize = 12

      hs.hotkey.bind({"alt"}, "tab", function() switcher:next() end)
      hs.hotkey.bind({"alt", "shift"}, "tab", function() switcher:previous() end)

    '';
  };
}
