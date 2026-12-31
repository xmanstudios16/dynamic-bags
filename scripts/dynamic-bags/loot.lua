-- HOW MUCH FITS IN ONE LOOT BAG. Change these numbers as you like; the mod reads them again when the file is saved.
-- A bag can hold a mix: each piece takes its share of the bag. With $125,000 in marked bills it is half full, so 10 pieces of jewelry
-- still fit.
return {
  cash = 250000,       -- dollars in marked bills
  jewelry = 20,        -- pieces. The game's own number is 52
  drugs = 25,          -- packages
  gold = 6,            -- bars
  valuables = 12,      -- other things to sell
}
-- Things the game itself calls bigger than this stay as big as the game says: a piece that fills a whole bag still does. Marked bills
-- only count by what they are worth.
