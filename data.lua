-- The controls and the button on the shortcut bar.
data:extend({
  {
    type = "custom-input",
    name = "otto-summon",
    key_sequence = "ALT + V",
    action = "lua",
  },
  {
    type = "custom-input",
    name = "otto-drive-here",
    key_sequence = "CONTROL + ALT + mouse-button-2",
    action = "lua",
  },
  {
    type = "custom-input",
    name = "otto-drive-next",
    key_sequence = "SHIFT + CONTROL + ALT + mouse-button-2",
    action = "lua",
  },
  {
    type = "shortcut",
    name = "otto-summon",
    localised_name = { "controls.otto-summon" },
    localised_description = { "controls-description.otto-summon" },
    associated_control_input = "otto-summon",
    action = "lua",
    toggleable = true, -- it is lit while a vehicle is on its way to you
    icon = "__base__/graphics/icons/car.png",
    icon_size = 64,
    small_icon = "__base__/graphics/icons/car.png",
    small_icon_size = 64,
  },
})
-- The driving keys take over from the autopilot.
for _, key in pairs({ "up", "down", "left", "right" }) do
  data:extend({ {
    type = "custom-input",
    name = "otto-move-" .. key,
    key_sequence = "",
    linked_game_control = "move-" .. key,
    action = "lua",
  } })
end
