@testable import AppBundle
import Common
import Testing

@Suite(.aeroSpaceGlobalState)
struct BalanceSizesCommandTest {
    @Test
    func balancesTheWeights() async {
        let workspace = setUpTree("h_tiles(1:1 v_tiles:2(2:1 3:3) *4:3)")
        let output = await runCmd("balance-sizes", workspaceEnv: workspace.name)
        expectEqual(output, .ok)
        expectEqual(describeTree(weights: true), "h_tiles(1:2 v_tiles:2(2:2 3:2) *4:2)")
    }

    @Test
    func resizeImmediatelyAfterBalancePreservesTheTotalWeight() async {
        setUpTree("h_tiles(*1:2 2:4 3:6)")
        let output = await runCmd("balance-sizes && resize width 6")
        expectEqual(output, .ok)
        expectEqual(describeTree(weights: true), "h_tiles(*1:6 2:3 3:3)")
    }
}
