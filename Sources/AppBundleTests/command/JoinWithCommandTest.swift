@testable import AppBundle
import Common
import Testing

@Suite(.aeroSpaceGlobalState)
struct JoinWithCommandTest {
    @Test
    func joinsWithTheSibling() async {
        setUpTree("h_tiles(0 *1 2)")
        let output = await runCmd("join-with right")
        expectEqual(output, .ok)
        expectEqual(describeTree(), "h_tiles(0 v_tiles(*1 2))")
    }

    @Test(arguments: [
        // After the most recent window
        ("h_tiles(1 *2 v_tiles(3 4))", "join-with right", "h_tiles(1 v_tiles(3 *2 4))"),
        // First in the most recent container with the move's orientation
        ("h_tiles(v_tiles(1 h_tiles(3 4)) *2)", "join-with left", "h_tiles(v_tiles(1 h_tiles(*2 3 4)))"),
    ] as [(String, String, String)])
    func movesIntoTheNeighboringContainer(before: String, command: String, after: String) async {
        setUpTree(before)
        testWindow(3).markAsMostRecentChild()
        let output = await runCmd(command)
        expectEqual(output, .ok)
        expectEqual(describeTree(), after)
    }
}
