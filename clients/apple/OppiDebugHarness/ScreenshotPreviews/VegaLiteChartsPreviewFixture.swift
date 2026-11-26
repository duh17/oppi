#if DEBUG
import Foundation

/// The `markdown-math` preview's `charts` page (`SCREENSHOT_MATH_PAGE=charts`):
/// one assistant message with Vega-Lite blocks reading workspace files: pace
/// and heart-rate charts linked by a shared `scrub` param (touch and hold the
/// pace chart and the heart-rate cursor follows), a pace line over zone
/// bands, laps coloured by heart-rate zone (threshold) with a `lap` tap,
/// monthly spending against budget, weekly volume from a `csv id=` fence in
/// the reply itself, a block naming data the message does not carry (its card
/// offers "Send to agent"), and a 1,000,000-row CSV that must show "Too large
/// to draw here" without a hang. The data is generated, deterministic, and
/// shaped like a real long run.
enum VegaLiteChartsPreviewFixture {
    static let message = #"""
    ## Long run · 29.9 km

    Eight easy miles, a 7-mile block near threshold, then easy home.

    ```vega-lite
    {"title": "Pace", "height": 110, "data": {"url": "run.csv"},
     "encoding": {"x": {"field": "km", "type": "quantitative", "title": null, "axis": {"labelExpr": "datum.value + ' km'"}}},
     "layer": [
      {"mark": {"type": "line", "strokeWidth": 1.6},
       "encoding": {"y": {"field": "pace", "type": "quantitative", "title": "Pace", "scale": {"reverse": true, "zero": false},
                          "axis": {"labelExpr": "floor(datum.value) + ':' + (round((datum.value % 1) * 60) < 10 ? '0' : '') + round((datum.value % 1) * 60)"}}}},
      {"params": [{"name": "scrub", "select": {"type": "point", "encodings": ["x"], "on": "pointermove", "nearest": true}}],
       "mark": {"type": "rule", "color": "#e0af68", "strokeWidth": 1.5},
       "encoding": {"opacity": {"condition": {"param": "scrub", "empty": false, "value": 1}, "value": 0}}}
     ]}
    ```

    ```vega-lite
    {"title": "Heart rate", "height": 110, "data": {"url": "run.csv"},
     "encoding": {"x": {"field": "km", "type": "quantitative", "title": null, "axis": {"labelExpr": "datum.value + ' km'"}}},
     "layer": [
      {"mark": {"type": "line", "strokeWidth": 1.6, "color": "#f7768e"},
       "encoding": {"y": {"field": "hr", "type": "quantitative", "title": "HR", "scale": {"zero": false}},
                    "tooltip": [{"field": "km", "title": "km", "format": ".1f"}, {"field": "hr", "title": "HR", "format": ".0f"}]}},
      {"params": [{"name": "scrub", "select": {"type": "point", "encodings": ["x"], "on": "pointermove", "nearest": true}}],
       "mark": {"type": "rule", "color": "#e0af68", "strokeWidth": 1.5},
       "encoding": {"opacity": {"condition": {"param": "scrub", "empty": false, "value": 1}, "value": 0}}}
     ]}
    ```

    ```vega-lite
    {"title": {"text": "Pace against your run zones", "subtitle": "Bands from your Strava run zones"},
     "height": 180,
     "layer": [
      {"data": {"values": [
         {"z": "Easy", "a": 5.3, "b": 4.88, "c": "#565f89"},
         {"z": "Moderate", "a": 4.88, "b": 4.2, "c": "#7aa2f7"},
         {"z": "Tempo", "a": 4.2, "b": 3.77, "c": "#9ece6a"},
         {"z": "Threshold", "a": 3.77, "b": 3.7, "c": "#e0af68"}]},
       "mark": {"type": "rect", "opacity": 0.16, "clip": true},
       "encoding": {"y": {"field": "a", "type": "quantitative", "scale": {"domain": [5.3, 3.7]}}, "y2": {"field": "b"},
                    "color": {"field": "c", "type": "nominal", "scale": null}}},
      {"data": {"url": "run.csv"},
       "transform": [{"window": [{"op": "mean", "field": "pace", "as": "p"}], "frame": [-3, 3]}],
       "mark": {"type": "line", "strokeWidth": 1.8, "clip": true},
       "encoding": {"x": {"field": "km", "type": "quantitative", "title": null, "axis": {"labelExpr": "datum.value + ' km'"}},
                    "y": {"field": "p", "type": "quantitative", "title": "Pace",
                          "axis": {"labelExpr": "floor(datum.value) + ':' + (round((datum.value % 1) * 60) < 10 ? '0' : '') + round((datum.value % 1) * 60)"}}}}
     ]}
    ```

    ```vega-lite
    {"title": {"text": "Mile splits by heart-rate zone", "subtitle": "Z1 <140 · Z2 140–149 · Z3 150–159 · Z4 160–170 · Z5 171+"},
     "height": 170,
     "data": {"url": "laps.csv"},
     "transform": [{"calculate": "datum.hr < 140 ? 'Z1' : datum.hr < 150 ? 'Z2' : datum.hr < 160 ? 'Z3' : datum.hr < 171 ? 'Z4' : 'Z5'", "as": "zone"}],
     "layer": [
      {"params": [{"name": "lap", "select": {"type": "point", "fields": ["lap"]}}],
       "mark": {"type": "bar", "cornerRadiusEnd": 3},
       "encoding": {
         "opacity": {"condition": {"param": "lap", "value": 1}, "value": 0.3},
         "x": {"field": "lap", "type": "ordinal", "title": "Mile", "sort": null, "axis": {"labelAngle": 0}},
         "y": {"field": "pace", "type": "quantitative", "title": null, "scale": {"domain": [5.2, 3.7]},
               "axis": {"labelExpr": "floor(datum.value) + ':' + (round((datum.value % 1) * 60) < 10 ? '0' : '') + round((datum.value % 1) * 60)"}},
         "y2": {"datum": 5.2},
         "color": {"field": "hr", "type": "quantitative", "title": "HR zone",
                   "scale": {"type": "threshold", "domain": [140, 150, 160, 171], "range": ["#565f89", "#7aa2f7", "#9ece6a", "#e0af68", "#f7768e"]},
                   "legend": {"orient": "top"}}}},
      {"mark": {"type": "text", "dy": -6, "fontSize": 9, "color": "#9aa5ce"},
       "encoding": {"x": {"field": "lap", "type": "ordinal", "sort": null}, "y": {"field": "pace", "type": "quantitative"}, "text": {"field": "zone"}}}
     ]}
    ```

    November spending, against the budget you set:

    ```vega-lite
    {"title": "November: spent vs budget", "data": {"url": "spend.csv"}, "height": 200,
     "encoding": {"y": {"field": "category", "type": "nominal", "title": null, "sort": {"field": "spent", "order": "descending"}}},
     "layer": [
      {"mark": {"type": "bar", "color": "#3b4261", "cornerRadiusEnd": 3},
       "encoding": {"x": {"field": "budget", "type": "quantitative", "title": "USD", "axis": {"format": "$,.0f"}}}},
      {"mark": {"type": "bar", "height": 10, "cornerRadiusEnd": 3},
       "encoding": {"x": {"field": "spent", "type": "quantitative"},
                    "color": {"condition": {"test": "datum.spent > datum.budget", "value": "#f7768e"}, "value": "#9ece6a"}}}
     ]}
    ```

    By month, grouped:

    ```vega-lite
    {"title": "September to November", "data": {"values": [
       {"c": "Groceries", "m": "Sep", "v": 610}, {"c": "Groceries", "m": "Oct", "v": 655}, {"c": "Groceries", "m": "Nov", "v": 702},
       {"c": "Dining", "m": "Sep", "v": 220}, {"c": "Dining", "m": "Oct", "v": 310}, {"c": "Dining", "m": "Nov", "v": 395}]},
     "mark": "bar",
     "encoding": {"x": {"field": "c", "type": "nominal"}, "xOffset": {"field": "m"}, "y": {"field": "v", "type": "quantitative"}, "color": {"field": "m"}}}
    ```

    The last six weeks, straight from this reply:

    ```csv id=weeks
    week,km,quality
    1,42.5,Easy
    2,48.1,Easy
    3,55.0,Build
    4,61.2,Build
    5,38.4,Taper
    6,29.9,Race
    ```

    ```vega-lite
    {"title": "Weekly volume", "data": {"name": "weeks"}, "height": 170,
     "mark": {"type": "bar", "cornerRadiusEnd": 3},
     "encoding": {"x": {"field": "week", "type": "ordinal", "title": "Week"},
                  "y": {"field": "km", "type": "quantitative", "title": "km"},
                  "color": {"field": "quality", "type": "nominal", "legend": {"orient": "top"}}}}
    ```

    A block naming data this message does not carry:

    ```vega-lite
    {"title": "Race summary", "data": {"name": "summary"}, "height": 150, "mark": "bar",
     "encoding": {"x": {"field": "split", "type": "ordinal", "title": "Split"},
                  "y": {"field": "pace", "type": "quantitative", "title": "Pace"}}}
    ```

    Every second of the run, straight from the watch:

    ```vega-lite
    {"title": "Raw 1 Hz stream", "data": {"url": "stream-1m.csv"}, "mark": "line",
     "encoding": {"x": {"field": "t", "type": "quantitative"}, "y": {"field": "hr", "type": "quantitative"}}}
    ```
    """#

    static var resourceAccess: MarkdownResourceAccess {
        MarkdownResourceAccess(
            identity: .init(serverID: "preview", workspaceID: "ws", serverBaseURL: URL(string: "https://oppi.invalid")),
            fetchWorkspaceFile: { _, path, _ in
                .modified(try await Task.detached(priority: .userInitiated) { try file(path) }.value, version: nil)
            }
        )
    }

    private static func file(_ path: String) throws -> Data {
        switch path {
        case "run.csv": return Data(runCSV.utf8)
        case "laps.csv": return Data(lapsCSV.utf8)
        case "spend.csv":
            return Data("""
            category,spent,budget
            Housing,2450,2450
            Groceries,968,700
            Dining out,795,350
            Shopping,412,400
            Utilities,231,300
            Fitness,215,150
            Transport,212,250
            Health,96,100
            """.utf8)
        case "stream-1m.csv": return streamCSV()
        default: throw CocoaError(.fileNoSuchFile)
        }
    }

    /// Pace through the run: easy, a block near threshold, easy home.
    private static func pace(atKm km: Double) -> Double {
        let base = km < 13 ? 4.72 - km * 0.008 : (km < 24.2 ? 4.02 : 4.55 + (km - 24.2) * 0.04)
        return base + 0.07 * sin(km * 2.3) + 0.04 * sin(km * 7.1)
    }

    private static let runCSV: String = {
        let rows = (0 ..< 300).map { i -> String in
            let km = Double(i) * 0.1
            let hr = 118 + min(km * 2.2, 40) + (km > 13 && km < 24.2 ? 8 : 0)
            return String(format: "%.2f,%.2f,%.0f", km, pace(atKm: km), hr)
        }
        return "km,pace,hr\n" + rows.joined(separator: "\n")
    }()

    private static let lapsCSV: String = {
        let rows = (1 ... 19).map { lap -> String in
            let km = (Double(lap) - 0.5) * 1.609
            let hr = lap < 9 ? 122 + lap * 3 : (lap < 16 ? 154 + (lap - 9) * 2 : 160 - (lap - 16))
            return String(format: "%d,%.2f,%d", lap, pace(atKm: km), hr)
        }
        return "lap,pace,hr\n" + rows.joined(separator: "\n")
    }()

    /// One million rows at 1 Hz, about 30 MB: over the 5 MB CSV cap.
    private static func streamCSV() -> Data {
        var data = Data("t,hr,pace,alt\n".utf8)
        data.reserveCapacity(32_000_000)
        for second in 0 ..< 1_000_000 {
            data.append(contentsOf: "\(second),\(120 + second % 50),4.\(second % 90 + 10),\(14 + second % 30)\n".utf8)
        }
        return data
    }
}
#endif
