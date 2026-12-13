# Home rails from the server: design

`HomeView` builds Home from two calls today: `GET /users/{id}/recommendations` for "For you" and `GET /tmdb/popular` for Highlights. The app hides "For you" when the server returns popular fallback rows, so most users see only the Highlights wall.

This design moves the layout decision to the server. The app asks for one ordered list of rails and renders the list. A user whose account has a seed genre, such as horror, gets that genre first.

## Flow

```mermaid
flowchart LR
    subgraph app["iOS app"]
        view["HomeView"]
        cat["Catalog.home(uid)"]
        client["APIClient.home(uid)"]
        rail["RailView: picks, chain, wall"]
    end

    subgraph server["rated-api"]
        homeep["GET /users/{id}/home"]
        old["GET /users/{id}/recommendations and GET /tmdb/popular"]
    end

    view --> cat
    cat --> client
    client -->|"200"| homeep
    client -->|"404 or network error: old backend"| old
    cat -->|"ordered rails"| view
    view --> rail
```

## Contract

The app decodes this shape. Unknown `kind` values are skipped, so the server can add a rail type without an app release.

```json
{
	"seed": "horror",
	"rails": [
		{
			"id": "for_you",
			"title": "For you",
			"kind": "picks",
			"items": [
				{
					"movie": {"movie_id": "tmdb-1008042", "title": "Talk to Me", "poster_url": "...", "year": 2023},
					"because": {"kind": "same_director", "text": "Because you loved Bring Her Back: same directors"}
				}
			]
		},
		{"id": "chain-trapped", "title": "Trapped", "kind": "chain", "items": []},
		{"id": "highlights", "title": "Highlights", "kind": "wall", "items": []}
	]
}
```

## How each rail renders

| `kind` | Layout | Caption under the poster |
|---|---|---|
| `picks` | Horizontal row of 105 by 148 posters, as "For you" is today | `because.text`, two lines at most |
| `chain` | Horizontal row with an arrow between posters; the row reads left to right | `because.text`, the link to the poster before |
| `wall` | Full-width poster grid, as Highlights is today | none |

Rails render in the order the server sends. The app adds no rail of its own and hides none.

## Changes in the app

- `APIClient`: add `home(_ uid:)` and the `APIHome`, `APIRail`, `APIRailItem`, and `APIBecause` types.
- `Catalog`: add `home(_ uid:)`. On a 404 or a network error, build the same rail list from `recommendations` and `popular`, so builds that point at an older backend keep the Home they have now.
- `HomeView`: replace the `forYou` and `highlights` state with one `rails` array. Replace the two fixed sections with a `ForEach` over rails.
- Reload Home after the user rates a film. Today a new rating shows only after pull-to-refresh.
- Show one line when every rail is empty: "Rate a few films to get picks."

## Delivery

1. This document.
2. `APIClient.home`, `Catalog.home` with the fallback, and `RailView`. Check: unit tests decode the contract and cover the 404 fallback.
3. `HomeView` on rails. Check: a simulator run against a backend that serves `/home` shows the seeded genre first, and a run against the current backend shows the Home of today.

Simulator builds and over-the-air installs cover testing. No TestFlight build is part of this work.
