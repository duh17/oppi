import Foundation

/// `vega-statistics` ported line for line (bins, quantiles, the bootstrap
/// interval, regressions, loess and adaptive curve sampling), so a native
/// histogram, trend line or error band has the official engine's numbers.
/// `VegaLiteParityTests` checks them against goldens the bundled engine wrote.
enum VegaLiteStatistics {
    // MARK: Bins

    /// `bin.js`: the bins' start, stop and step for `extent`.
    static func bins(_ bin: VegaLiteSpec.Bin, extent: (Double, Double)) -> (start: Double, stop: Double, step: Double) {
        let maxbins = bin.maxbins ?? 20
        let base = bin.base ?? 10
        let logBase = log(base)
        let divide = bin.divide ?? [5, 2]
        var low = extent.0, high = extent.1
        let span = high - low != 0 ? high - low : (abs(low) != 0 ? abs(low) : 1)
        var step: Double
        if let given = bin.step, given != 0 {
            step = given
        } else if let steps = bin.steps, !steps.isEmpty {
            let target = span / maxbins
            var i = 0
            while i < steps.count, steps[i] < target { i += 1 }
            step = steps[Swift.max(0, i - 1)]
        } else {
            let level = ceil(log(maxbins) / logBase)
            let minstep = bin.minstep ?? 0
            step = Swift.max(minstep, pow(base, jsRound(log(span) / logBase) - level))
            while ceil(span / step) > maxbins { step *= base }
            for divisor in divide {
                let candidate = step / divisor
                if candidate >= minstep, span / candidate <= maxbins { step = candidate }
            }
        }
        let logStep = log(step)
        let precision = logStep >= 0 ? 0 : Double(Int(-logStep / logBase) + 1)
        let eps = pow(base, -precision - 1)
        if bin.nice ?? true {
            let floored = floor(low / step + eps) * step
            low = low < floored ? floored - step : floored
            high = ceil(high / step) * step
        }
        return (low, high == low ? low + step : high, step)
    }

    /// JavaScript's `Math.round`: halves round up, toward +∞.
    private static func jsRound(_ x: Double) -> Double { floor(x + 0.5) }

    // MARK: Quantiles

    /// d3's `quantileSorted` (R-7): linear between the closest ranks.
    static func quantile(_ sorted: [Double], _ p: Double) -> Double {
        guard let first = sorted.first else { return .nan }
        if p <= 0 || sorted.count < 2 { return first }
        if p >= 1 { return sorted[sorted.count - 1] }
        let i = Double(sorted.count - 1) * p
        let i0 = Int(floor(i))
        let value0 = sorted[i0]
        return value0 + (sorted[i0 + 1] - value0) * (i - Double(i0))
    }

    /// `bootstrapCI.js` with 1,000 samples at α = 0.05. Vega draws its
    /// samples from `Math.random`; this draws them from Vega's own seeded
    /// LCG (`lcg.js`), so a chart is the same on every layout.
    static func bootstrapCI(_ values: [Double]) -> (Double, Double) {
        let n = values.count
        var seed = 42.0
        func random() -> Double {
            seed = (1_103_515_245 * seed + 12345).truncatingRemainder(dividingBy: 2_147_483_647)
            return seed / 2_147_483_647
        }
        var means = [Double](repeating: 0, count: 1000)
        for j in means.indices {
            var sum = 0.0
            for _ in 0 ..< n { sum += values[Swift.min(n - 1, Int(random() * Double(n)))] }
            means[j] = sum / Double(n)
        }
        means.sort()
        return (quantile(means, 0.025), quantile(means, 0.975))
    }

    // MARK: Regression

    /// Vega's `Regression` transform for one group: the fit's points over
    /// `extent` (else the x extent). A line takes its two ends; a curve is
    /// sampled adaptively (`sampleCurve`, 25 to 200 steps). No points when the
    /// group has no more points than the method has parameters.
    static func regression(x: [Double], y: [Double], method: String, order: Int, extent: [Double]?) -> [(Double, Double)] {
        let parameters = method == "poly" ? order : (method == "quad" ? 2 : 1)
        guard x.count > parameters else { return [] }
        let predict: (Double) -> Double
        switch method {
        case "log": predict = logFit(x, y)
        case "exp": predict = expFit(x, y)
        case "pow": predict = powFit(x, y)
        case "quad": predict = quadFit(x, y)
        case "poly": predict = polyFit(x, y, order: order)
        default: predict = linearFit(x, y)
        }
        var domain: (Double, Double)
        if let extent, extent.count == 2, !(method == "log" && extent[0] <= 0) {
            domain = (extent[0], extent[1])
        } else {
            domain = (x.min() ?? 0, x.max() ?? 0)
        }
        if method == "linear" {
            return [(domain.0, predict(domain.0)), (domain.1, predict(domain.1))]
        }
        return sampleCurve(predict, extent: domain, minSteps: 25, maxSteps: 200)
    }

    /// `ols.js`.
    private static func ols(_ uX: Double, _ uY: Double, _ uXY: Double, _ uX2: Double) -> (Double, Double) {
        let delta = uX2 - uX * uX
        let slope = abs(delta) < 1e-24 ? 0 : (uXY - uX * uY) / delta
        return (uY - slope * uX, slope)
    }

    /// `points.js`: the values mean-centred, and their means.
    private static func centred(_ x: [Double], _ y: [Double]) -> (x: [Double], y: [Double], ux: Double, uy: Double) {
        var ux = 0.0, uy = 0.0
        for i in x.indices {
            ux += (x[i] - ux) / Double(i + 1)
            uy += (y[i] - uy) / Double(i + 1)
        }
        return (x.map { $0 - ux }, y.map { $0 - uy }, ux, uy)
    }

    private static func linearFit(_ x: [Double], _ y: [Double]) -> (Double) -> Double {
        var mx = 0.0, my = 0.0, mxy = 0.0, mx2 = 0.0
        for i in x.indices {
            let n = Double(i + 1)
            mx += (x[i] - mx) / n
            my += (y[i] - my) / n
            mxy += (x[i] * y[i] - mxy) / n
            mx2 += (x[i] * x[i] - mx2) / n
        }
        let (a, b) = ols(mx, my, mxy, mx2)
        return { a + b * $0 }
    }

    private static func logFit(_ x: [Double], _ y: [Double]) -> (Double) -> Double {
        var mx = 0.0, my = 0.0, mxy = 0.0, mx2 = 0.0
        for i in x.indices {
            let n = Double(i + 1), lx = log(x[i])
            mx += (lx - mx) / n
            my += (y[i] - my) / n
            mxy += (lx * y[i] - mxy) / n
            mx2 += (lx * lx - mx2) / n
        }
        let (a, b) = ols(mx, my, mxy, mx2)
        return { a + b * log($0) }
    }

    private static func expFit(_ x: [Double], _ y: [Double]) -> (Double) -> Double {
        let c = centred(x, y)
        var yl = 0.0, xy = 0.0, xyl = 0.0, x2y = 0.0
        for i in x.indices {
            let n = Double(i + 1), dx = c.x[i], dy = y[i], ly = log(dy), product = dx * dy
            yl += (dy * ly - yl) / n
            xy += (product - xy) / n
            xyl += (product * ly - xyl) / n
            x2y += (dx * product - x2y) / n
        }
        let (c0, c1) = ols(xy / c.uy, yl / c.uy, xyl / c.uy, x2y / c.uy)
        let ux = c.ux
        return { exp(c0 + c1 * ($0 - ux)) }
    }

    private static func powFit(_ x: [Double], _ y: [Double]) -> (Double) -> Double {
        var mx = 0.0, my = 0.0, mxy = 0.0, mx2 = 0.0
        for i in x.indices {
            let n = Double(i + 1), lx = log(x[i]), ly = log(y[i])
            mx += (lx - mx) / n
            my += (ly - my) / n
            mxy += (lx * ly - mxy) / n
            mx2 += (lx * lx - mx2) / n
        }
        let (a, b) = ols(mx, my, mxy, mx2)
        let scale = exp(a)
        return { scale * pow($0, b) }
    }

    private static func quadFit(_ x: [Double], _ y: [Double]) -> (Double) -> Double {
        let c = centred(x, y)
        var x2 = 0.0, x3 = 0.0, x4 = 0.0, xy = 0.0, x2y = 0.0
        for i in c.x.indices {
            let n = Double(i + 1), dx = c.x[i], dy = c.y[i], sq = dx * dx
            x2 += (sq - x2) / n
            x3 += (sq * dx - x3) / n
            x4 += (sq * sq - x4) / n
            xy += (dx * dy - xy) / n
            x2y += (sq * dy - x2y) / n
        }
        let x2x2 = x4 - x2 * x2
        let d = x2 * x2x2 - x3 * x3
        let a = (x2y * x2 - xy * x3) / d
        let b = (xy * x2x2 - x2y * x3) / d
        let constant = -a * x2
        let ux = c.ux, uy = c.uy
        return { value in
            let v = value - ux
            return a * v * v + b * v + constant + uy
        }
    }

    private static func polyFit(_ x: [Double], _ y: [Double], order: Int) -> (Double) -> Double {
        if order == 0 {
            let mean = y.reduce(0, +) / Double(Swift.max(y.count, 1))
            return { _ in mean }
        }
        if order == 1 { return linearFit(x, y) }
        if order == 2 { return quadFit(x, y) }
        let c = centred(x, y)
        let k = order + 1
        var lhs: [Double] = []
        var matrix: [[Double]] = []
        for i in 0 ..< k {
            var v = 0.0
            for l in c.x.indices { v += pow(c.x[l], Double(i)) * c.y[l] }
            lhs.append(v)
            var row = [Double](repeating: 0, count: k)
            for j in 0 ..< k {
                var s = 0.0
                for l in c.x.indices { s += pow(c.x[l], Double(i + j)) }
                row[j] = s
            }
            matrix.append(row)
        }
        matrix.append(lhs)
        let coef = gaussianElimination(&matrix)
        let ux = c.ux, uy = c.uy
        return { value in
            let v = value - ux
            var result = uy + coef[0] + coef[1] * v + coef[2] * v * v
            for i in 3 ..< k { result += coef[i] * pow(v, Double(i)) }
            return result
        }
    }

    /// `poly.js`'s solver, on its column-major matrix.
    private static func gaussianElimination(_ matrix: inout [[Double]]) -> [Double] {
        let n = matrix.count - 1
        var coef = [Double](repeating: 0, count: n)
        for i in 0 ..< n {
            var r = i
            for j in (i + 1) ..< Swift.max(i + 1, n) where abs(matrix[i][j]) > abs(matrix[i][r]) { r = j }
            for k in i ..< (n + 1) { matrix[k].swapAt(i, r) }
            for j in (i + 1) ..< Swift.max(i + 1, n) {
                for k in stride(from: n, through: i, by: -1) {
                    matrix[k][j] -= (matrix[k][i] * matrix[i][j]) / matrix[i][i]
                }
            }
        }
        for j in stride(from: n - 1, through: 0, by: -1) {
            var t = 0.0
            for k in (j + 1) ..< Swift.max(j + 1, n) { t += matrix[k][j] * coef[k] }
            coef[j] = (matrix[n][j] - t) / matrix[j][j]
        }
        return coef
    }

    // MARK: Loess

    /// `loess.js`: locally weighted regression with `bandwidth` of the points
    /// as neighbours and two robustness iterations; one output point per
    /// distinct x, in x order.
    static func loess(x: [Double], y: [Double], bandwidth: Double) -> [(Double, Double)] {
        // `points(..., sort = true)`: a stable sort by x, then mean-centred.
        let order = x.indices.sorted { x[$0] < x[$1] || (x[$0] == x[$1] && $0 < $1) }
        let c = centred(order.map { x[$0] }, order.map { y[$0] })
        let xv = c.x, yv = c.y, n = xv.count
        guard n > 0 else { return [] }
        let neighbours = Swift.max(2, Int(bandwidth * Double(n)))
        var yhat = [Double](repeating: 0, count: n)
        var residuals = [Double](repeating: 0, count: n)
        var robustWeights = [Double](repeating: 1, count: n)
        let epsilon = 1e-12
        for iteration in 0 ... 2 {
            // The fits are n × neighbours weighted sums: they read the buffers unchecked.
            xv.withUnsafeBufferPointer { xs in
                yv.withUnsafeBufferPointer { ys in
                    robustWeights.withUnsafeBufferPointer { weights in
                        fit(xs, ys, weights, neighbours: neighbours, yhat: &yhat, residuals: &residuals)
                    }
                }
            }
            if iteration == 2 { break }
            let medianResidual = quantile(residuals.sorted(), 0.5)
            if abs(medianResidual) < epsilon { break }
            for i in 0 ..< n {
                let arg = residuals[i] / (6 * medianResidual)
                robustWeights[i] = arg >= 1 ? epsilon : (1 - arg * arg) * (1 - arg * arg)
            }
        }
        // One point per distinct x. Vega's running update starts its count at
        // one, so a repeated x takes the second estimate, then averages on.
        var output: [(Double, Double)] = []
        var count = 0
        for i in 0 ..< n {
            let v = xv[i] + c.ux
            if let last = output.last, last.0 == v {
                count += 1
                output[output.count - 1].1 += (yhat[i] - last.1) / Double(count)
            } else {
                count = 0
                output.append((v, yhat[i]))
            }
        }
        return output.map { ($0.0, $0.1 + c.uy) }
    }

    /// One robustness pass of `loess.js`: each point's local linear fit over its
    /// window of `neighbours`, tricube-weighted by distance and by `weights`.
    private static func fit(
        _ xv: UnsafeBufferPointer<Double>, _ yv: UnsafeBufferPointer<Double>, _ weights: UnsafeBufferPointer<Double>,
        neighbours: Int, yhat: inout [Double], residuals: inout [Double]
    ) {
        let n = xv.count
        var left = 0, right = neighbours - 1
        for i in 0 ..< n {
            let dx = xv[i]
            let i0 = left, i1 = Swift.min(right, n - 1)
            let edge = (dx - xv[i0]) > (xv[i1] - dx) ? i0 : i1
            let gap = abs(xv[edge] - dx)
            let denominator = 1 / (gap != 0 ? gap : 1)
            var w = 0.0, sx = 0.0, sy = 0.0, sxy = 0.0, sx2 = 0.0
            var k = i0
            while k <= i1 {
                let xk = xv[k], yk = yv[k]
                let u = abs(dx - xk) * denominator
                let t = 1 - u * u * u
                let weight = t * t * t * weights[k]
                let xkw = xk * weight
                w += weight
                sx += xkw
                sy += yk * weight
                sxy += yk * xkw
                sx2 += xk * xkw
                k += 1
            }
            let (a, b) = ols(sx / w, sy / w, sxy / w, sx2 / w)
            yhat[i] = a + b * dx
            residuals[i] = abs(yv[i] - yhat[i])
            // Slide the window right while the next point is no farther than the leftmost.
            let next = i + 1
            guard next < n else { continue }
            let value = xv[next]
            var probe = right + 1
            while probe < n, next > left, xv[probe] - value <= value - xv[left] {
                left += 1
                right = probe
                probe += 1
            }
        }
    }

    // MARK: Curve sampling

    /// `sampleCurve.js`: `f` sampled on a uniform grid of `minSteps`, then
    /// subdivided where the curve turns more than half a degree, down to
    /// `maxSteps` of the span.
    static func sampleCurve(_ f: (Double) -> Double, extent: (Double, Double), minSteps: Int, maxSteps: Int) -> [(Double, Double)] {
        func point(_ x: Double) -> (Double, Double) { (x, f(x)) }
        let minX = extent.0, maxX = extent.1, span = maxX - minX
        let stop = span / Double(maxSteps)
        var prev = [point(minX)]
        var next: [(Double, Double)] = [point(maxX)]
        var i = minSteps - 1
        while i > 0 {
            next.append(point(minX + Double(i) / Double(minSteps) * span))
            i -= 1
        }
        var p0 = prev[0]
        let sx = 1 / span
        var low = p0.1, high = p0.1
        for p in next {
            if p.1 < low { low = p.1 }
            if p.1 > high { high = p.1 }
        }
        let sy = 1 / (high - low)
        let minRadians = 0.5 * Double.pi / 180
        func angleDelta(_ p: (Double, Double), _ q: (Double, Double), _ r: (Double, Double)) -> Double {
            let a0 = atan2(sy * (r.1 - p.1), sx * (r.0 - p.0))
            let a1 = atan2(sy * (q.1 - p.1), sx * (q.0 - p.0))
            return abs(a0 - a1)
        }
        while let p1 = next.last {
            let pm = point((p0.0 + p1.0) / 2)
            if pm.0 - p0.0 >= stop, angleDelta(p0, pm, p1) > minRadians {
                next.append(pm)
            } else {
                p0 = p1
                prev.append(p1)
                next.removeLast()
            }
        }
        return prev
    }
}
