#if DEBUG
import Foundation

/// The `markdown-math` preview's `vega-engine` page (`SCREENSHOT_MATH_PAGE=vega-engine`):
/// a training review whose first chart is inside the native subset and whose
/// other five are not (a facet, a `bin` histogram, a `boxplot`, a
/// `regression` layer, an `hconcat`), so they draw through the Vega engine.
/// The native renderer draws a facet, a histogram, a trend line and a concat
/// itself now, so those four carry `{"sample": 1000}` — every row here: the
/// subset has no case for `sample` (`VegaLiteSubset.transforms`), which is what
/// keeps them the engine's, and a sample larger than the rows draws them as
/// they are.
/// Sixteen weeks of run, ride and swim activities, generated deterministically
/// in the shape a training export has, served as workspace files.
enum VegaEngineChartsPreviewFixture {
    static let message = #"""
    ## Sixteen weeks of training

    Volume held through the build, with the long rides carrying most of it.

    ```vega-lite
    {"title": "Weekly hours", "data": {"url": "training/weekly.csv"}, "height": 150,
     "mark": {"type": "bar", "cornerRadiusEnd": 2},
     "encoding": {"x": {"field": "week", "type": "temporal", "title": null, "axis": {"format": "%b %d"}},
                  "y": {"field": "hours", "type": "quantitative", "title": "hours", "stack": "zero"},
                  "color": {"field": "sport", "type": "nominal", "title": null, "legend": {"orient": "top"}}}}
    ```

    Each sport on its own row:

    ```vega-lite
    {"title": "Weekly hours by sport", "data": {"url": "training/weekly.csv"}, "columns": 1,
     "facet": {"field": "sport", "type": "nominal", "title": null},
     "spec": {"width": 300, "height": 70, "transform": [{"sample": 1000}], "mark": {"type": "bar", "width": 8},
              "encoding": {"x": {"field": "week", "type": "temporal", "title": null, "axis": {"format": "%b %d"}},
                           "y": {"field": "hours", "type": "quantitative", "title": "hours"}}}}
    ```

    How far the rides went:

    ```vega-lite
    {"title": "Ride distance", "data": {"url": "training/activities.csv"},
     "transform": [{"filter": "datum.sport === 'Ride'"}, {"sample": 1000}], "mark": "bar",
     "encoding": {"x": {"bin": {"maxbins": 16}, "field": "km", "type": "quantitative", "title": "km"},
                  "y": {"aggregate": "count", "type": "quantitative", "title": "rides"}}}
    ```

    ```vega-lite
    {"title": "Distance by sport", "data": {"url": "training/activities.csv"},
     "mark": {"type": "boxplot", "extent": "min-max"},
     "encoding": {"x": {"field": "sport", "type": "nominal", "title": null},
                  "y": {"field": "km", "type": "quantitative", "title": "km (square-root scale)", "scale": {"type": "sqrt"}},
                  "color": {"field": "sport", "type": "nominal", "legend": null}}}
    ```

    The harder the ride, the shorter it was:

    ```vega-lite
    {"title": "Ride distance against heart rate", "data": {"url": "training/activities.csv"},
     "transform": [{"filter": "datum.sport === 'Ride'"}, {"sample": 1000}],
     "layer": [
      {"mark": {"type": "point", "filled": true, "opacity": 0.7},
       "encoding": {"x": {"field": "avg_hr", "type": "quantitative", "title": "bpm", "scale": {"zero": false}},
                    "y": {"field": "km", "type": "quantitative", "title": "km"}}},
      {"transform": [{"regression": "km", "on": "avg_hr"}], "mark": {"type": "line", "strokeWidth": 2},
       "encoding": {"x": {"field": "avg_hr", "type": "quantitative"}, "y": {"field": "km", "type": "quantitative"}}}
     ]}
    ```

    Hours and distance side by side:

    ```vega-lite
    {"data": {"url": "training/weekly.csv"}, "hconcat": [
      {"title": "Hours", "width": 130, "height": 110, "transform": [{"sample": 1000}], "mark": "bar",
       "encoding": {"x": {"field": "week", "type": "temporal", "title": null, "axis": {"format": "%b"}},
                    "y": {"field": "hours", "type": "quantitative", "title": null},
                    "color": {"field": "sport", "type": "nominal", "title": null, "legend": {"orient": "top"}}}},
      {"title": "Kilometres", "width": 130, "height": 110, "transform": [{"sample": 1000}], "mark": {"type": "line", "point": true},
       "encoding": {"x": {"field": "week", "type": "temporal", "title": null, "axis": {"format": "%b"}},
                    "y": {"field": "km", "type": "quantitative", "title": null},
                    "color": {"field": "sport", "type": "nominal"}}}]}
    ```
    """#

    static var resourceAccess: MarkdownResourceAccess {
        MarkdownResourceAccess(
            identity: .init(serverID: "preview", workspaceID: "ws", serverBaseURL: URL(string: "https://oppi.invalid")),
            fetchWorkspaceFile: { _, path, _ in
                switch path {
                case "training/weekly.csv": return .modified(Data(weeklyCSV.utf8), version: nil)
                case "training/activities.csv": return .modified(Data(activitiesCSV.utf8), version: nil)
                default: throw CocoaError(.fileNoSuchFile)
                }
            }
        )
    }

    private struct Activity {
        let week: Int
        let sport: String
        let km: Double
        let hours: Double
        let heartRate: Int
    }

    /// Three runs, two rides and two swims a week, building for twelve weeks
    /// and easing for four; a long ride and a long run each weekend.
    private static let activities: [Activity] = {
        var out: [Activity] = []
        for week in 0 ..< 16 {
            let build = week < 12 ? 1 + Double(week) * 0.04 : 1.3 - Double(week - 11) * 0.12
            for run in 0 ..< 3 {
                let km = (run == 2 ? 18 : 8 + Double((week + run) % 4)) * build
                out.append(Activity(week: week, sport: "Run", km: km, hours: km / 11.5, heartRate: 138 + (week * 5 + run * 7) % 18))
            }
            for ride in 0 ..< 2 {
                let km = (ride == 1 ? 85 : 38 + Double((week * 3 + ride) % 9)) * build
                out.append(Activity(
                    week: week, sport: "Ride", km: km, hours: km / 27,
                    heartRate: 118 + Int(km / 4) % 20 + (week * 7 + ride * 3) % 9
                ))
            }
            for swim in 0 ..< 2 {
                let km = (2.2 + Double((week + swim) % 3) * 0.3) * min(build, 1.2)
                out.append(Activity(week: week, sport: "Swim", km: km, hours: km / 2.9, heartRate: 128 + (week + swim * 5) % 12))
            }
        }
        return out
    }()

    private static func monday(_ week: Int) -> String {
        let date = Date(timeIntervalSince1970: 1_756_684_800 + Double(week) * 7 * 86_400)
        return ISO8601DateFormatter.string(from: date, timeZone: .gmt, formatOptions: [.withFullDate])
    }

    private static let weeklyCSV: String = {
        var rows = ["week,sport,hours,km,load"]
        for week in 0 ..< 16 {
            for sport in ["Run", "Ride", "Swim"] {
                let done = activities.filter { $0.week == week && $0.sport == sport }
                let hours = done.reduce(0) { $0 + $1.hours }, km = done.reduce(0) { $0 + $1.km }
                rows.append(String(format: "%@,%@,%.1f,%.1f,%.0f", monday(week), sport, hours, km, hours * 62))
            }
        }
        return rows.joined(separator: "\n")
    }()

    private static let activitiesCSV: String = {
        "date,sport,km,hours,avg_hr\n" + activities.map {
            String(format: "%@,%@,%.1f,%.2f,%d", monday($0.week), $0.sport, $0.km, $0.hours, $0.heartRate)
        }.joined(separator: "\n")
    }()
}
#endif
