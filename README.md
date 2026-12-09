# Money Generator

A simple Roblox tycoon: every player gets their own plot, builds generators on it,
and the generators make $ every second. Generators can be upgraded, progress is saved in DataStore.

All the code is in one file: [`src/MoneyGenerator.server.luau`](src/MoneyGenerator.server.luau)

To run it: create an empty place, put the script in ServerScriptService and press Play.
The script builds the map by itself. For saves to work in Studio the place has to be published
and Game Settings → Security → Enable Studio Access to API Services turned on.

Controls: step on a green pad to buy a generator, walk up to a generator and press E to upgrade it.
