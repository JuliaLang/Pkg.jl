# This file is a part of Julia. License is MIT: https://julialang.org/license

module ResolveTest
import ..Pkg # ensure we are using the correct Pkg

using Test
using Pkg.Types
using Pkg.Types: VersionBound
using UUIDs
using Pkg.Resolve
import Pkg.Resolve: VersionWeight, add_reqs!, simplify_graph!, ResolverError, ResolverTimeoutError, Fixed, Requires

include("utils.jl")
using .Utils
include("resolve_utils.jl")
using .ResolveUtils
import .ResolveUtils: graph_from_data, reqs_from_data, pkguuid, storeuuid

# Check that VersionWeight keeps the same ordering as VersionNumber

vlst = [
    v"0.0.0",
    v"0.0.1",
    v"0.1.0",
    v"0.1.1",
    v"1.0.0",
    v"1.0.1",
    v"1.1.0",
    v"1.1.1",
]

for v1 in vlst, v2 in vlst
    vw1 = VersionWeight(v1)
    vw2 = VersionWeight(v2)
    clt = v1 < v2
    @test clt == (vw1 < vw2)
    ceq = v1 == v2
    @test ceq == (vw1 == vw2)
end

@testset "schemes" begin
    VERBOSE && @info("SCHEME 1")
    ## DEPENDENCY SCHEME 1: TWO PACKAGES, DAG
    deps_data = Any[
        ["A", v"1", "B", "1-*"],
        ["A", v"2", "B", "2-*"],
        ["B", v"1"],
        ["B", v"2"],
    ]

    @test sanity_tst(deps_data)
    @test sanity_tst(deps_data, pkgs = ["A", "B"])
    @test sanity_tst(deps_data, pkgs = ["B"])
    @test sanity_tst(deps_data, pkgs = ["A"])

    # require just B
    reqs_data = Any[
        ["B", "*"],
    ]

    want_data = Dict("B" => v"2")
    resolve_tst(deps_data, reqs_data, want_data)
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require just A: must bring in B
    reqs_data = Any[
        ["A", "*"],
    ]
    want_data = Dict("A" => v"2", "B" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)


    VERBOSE && @info("SCHEME 2")
    ## DEPENDENCY SCHEME 2: TWO PACKAGES, CYCLIC
    deps_data = Any[
        ["A", v"1", "B", "2-*"],
        ["A", v"2", "B", "1-*"],
        ["B", v"1", "A", "2-*"],
        ["B", v"2", "A", "1-*"],
    ]

    @test sanity_tst(deps_data)

    # require just A
    reqs_data = Any[
        ["A", "*"],
    ]
    want_data = Dict("A" => v"2", "B" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require just B, force lower version
    reqs_data = Any[
        ["B", "1"],
    ]
    want_data = Dict("A" => v"2", "B" => v"1")
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require just A, force lower version
    reqs_data = Any[
        ["A", "1"],
    ]
    want_data = Dict("A" => v"1", "B" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)


    VERBOSE && @info("SCHEME 3")
    ## DEPENDENCY SCHEME 3: THREE PACKAGES, CYCLIC, TWO MUTUALLY EXCLUSIVE SOLUTIONS
    deps_data = Any[
        ["A", v"1", "B", "2-*"],
        ["A", v"2", "B", "1"],
        ["B", v"1", "C", "2-*"],
        ["B", v"2", "C", "1"],
        ["C", v"1", "A", "1"],
        ["C", v"2", "A", "2-*"],
    ]

    @test sanity_tst(deps_data)

    # require just A (must choose solution which has the highest version for A)
    reqs_data = Any[
        ["A", "*"],
    ]
    want_data = Dict("A" => v"2", "B" => v"1", "C" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require just B (must choose solution which has the highest version for B)
    reqs_data = Any[
        ["B", "*"],
    ]
    want_data = Dict("A" => v"1", "B" => v"2", "C" => v"1")
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require just A, force lower version
    reqs_data = Any[
        ["A", "1"],
    ]
    want_data = Dict("A" => v"1", "B" => v"2", "C" => v"1")
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require A and C, incompatible versions
    reqs_data = Any[
        ["A", "1"],
        ["C", "2-*"],
    ]
    @test_throws ResolverError resolve_tst(deps_data, reqs_data)


    VERBOSE && @info("SCHEME 4")
    ## DEPENDENCY SCHEME 4: TWO PACKAGES, DAG, WITH TRIVIAL INCONSISTENCY
    deps_data = Any[
        ["A", v"1", "B", "2-*"],
        ["B", v"1"],
    ]

    @test sanity_tst(deps_data, [("A", v"1")])
    @test sanity_tst(deps_data, pkgs = ["B"])

    # require B (must not give errors)
    reqs_data = Any[
        ["B", "*"],
    ]
    want_data = Dict("B" => v"1")
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require A (must give an error)
    reqs_data = Any[
        ["A", "*"],
    ]
    @test_throws ResolverError resolve_tst(deps_data, reqs_data)


    VERBOSE && @info("SCHEME 5")
    ## DEPENDENCY SCHEME 5: THREE PACKAGES, DAG, WITH IMPLICIT INCONSISTENCY
    deps_data = Any[
        ["A", v"1", "B", "2-*"],
        ["A", v"1", "C", "2-*"],
        ["A", v"2", "B", "1"],
        ["A", v"2", "C", "1"],
        ["B", v"1", "C", "2-*"],
        ["B", v"2", "C", "2-*"],
        ["C", v"1"],
        ["C", v"2"],
    ]

    @test sanity_tst(deps_data, [("A", v"2")])
    @test sanity_tst(deps_data, pkgs = ["B"])
    @test sanity_tst(deps_data, pkgs = ["C"])

    # require A, any version (must use the highest non-inconsistent)
    reqs_data = Any[
        ["A", "*"],
    ]
    want_data = Dict("A" => v"1", "B" => v"2", "C" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require A, force highest version (impossible)
    reqs_data = Any[
        ["A", "2-*"],
    ]
    @test_throws ResolverError resolve_tst(deps_data, reqs_data)


    VERBOSE && @info("SCHEME 6")
    ## DEPENDENCY SCHEME 6: TWO PACKAGES, CYCLIC, TOTALLY INCONSISTENT
    deps_data = Any[
        ["A", v"1", "B", "2-*"],
        ["A", v"2", "B", "1"],
        ["B", v"1", "A", "1"],
        ["B", v"2", "A", "2-*"],
    ]

    @test sanity_tst(
        deps_data, [
            ("A", v"1"), ("A", v"2"),
            ("B", v"1"), ("B", v"2"),
        ]
    )

    # require A (impossible)
    reqs_data = Any[
        ["A", "*"],
    ]
    @test_throws ResolverError resolve_tst(deps_data, reqs_data)

    # require B (impossible)
    reqs_data = Any[
        ["B", "*"],
    ]
    @test_throws ResolverError resolve_tst(deps_data, reqs_data)


    VERBOSE && @info("SCHEME 7")
    ## DEPENDENCY SCHEME 7: THREE PACKAGES, CYCLIC, WITH INCONSISTENCY
    deps_data = Any[
        ["A", v"1", "B", "1"],
        ["A", v"2", "B", "2-*"],
        ["B", v"1", "C", "1"],
        ["B", v"2", "C", "2-*"],
        ["C", v"1", "A", "2-*"],
        ["C", v"2", "A", "2-*"],
    ]

    @test sanity_tst(
        deps_data, [
            ("A", v"1"), ("B", v"1"),
            ("C", v"1"),
        ]
    )

    # require A
    reqs_data = Any[
        ["A", "*"],
    ]
    want_data = Dict("A" => v"2", "B" => v"2", "C" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require C
    reqs_data = Any[
        ["C", "*"],
    ]
    want_data = Dict("A" => v"2", "B" => v"2", "C" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require C, lowest version (impossible)
    reqs_data = Any[
        ["C", "1"],
    ]
    @test_throws ResolverError resolve_tst(deps_data, reqs_data)


    VERBOSE && @info("SCHEME 8")
    ## DEPENDENCY SCHEME 8: THREE PACKAGES, CYCLIC, TOTALLY INCONSISTENT
    deps_data = Any[
        ["A", v"1", "B", "1"],
        ["A", v"2", "B", "2-*"],
        ["B", v"1", "C", "1"],
        ["B", v"2", "C", "2-*"],
        ["C", v"1", "A", "2-*"],
        ["C", v"2", "A", "1"],
    ]

    @test sanity_tst(
        deps_data, [
            ("A", v"1"), ("A", v"2"),
            ("B", v"1"), ("B", v"2"),
            ("C", v"1"), ("C", v"2"),
        ]
    )

    # require A (impossible)
    reqs_data = Any[
        ["A", "*"],
    ]
    @test_throws ResolverError resolve_tst(deps_data, reqs_data)

    # require B (impossible)
    reqs_data = Any[
        ["B", "*"],
    ]
    @test_throws ResolverError resolve_tst(deps_data, reqs_data)

    # require C (impossible)
    reqs_data = Any[
        ["C", "*"],
    ]
    @test_throws ResolverError resolve_tst(deps_data, reqs_data)

    VERBOSE && @info("SCHEME 9")
    ## DEPENDENCY SCHEME 9: SIX PACKAGES, DAG
    deps_data = Any[
        ["A", v"1"],
        ["A", v"2"],
        ["A", v"3"],
        ["B", v"1", "A", "1"],
        ["B", v"2", "A", "*"],
        ["C", v"1", "A", "2"],
        ["C", v"2", "A", "2-*"],
        ["D", v"1", "B", "1-*"],
        ["D", v"2", "B", "2-*"],
        ["E", v"1", "D", "*"],
        ["F", v"1", "A", "1-2"],
        ["F", v"1", "E", "*"],
        ["F", v"2", "C", "2-*"],
        ["F", v"2", "E", "*"],
    ]

    @test sanity_tst(deps_data)

    # require just F
    reqs_data = Any[
        ["F", "*"],
    ]
    want_data = Dict(
        "A" => v"3", "B" => v"2", "C" => v"2",
        "D" => v"2", "E" => v"1", "F" => v"2"
    )
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require just F, lower version
    reqs_data = Any[
        ["F", "1"],
    ]
    want_data = Dict(
        "A" => v"2", "B" => v"2", "D" => v"2",
        "E" => v"1", "F" => v"1"
    )
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require F and B; force lower B version -> must bring down F, A, and D versions too
    reqs_data = Any[
        ["F", "*"],
        ["B", "1"],
    ]
    want_data = Dict(
        "A" => v"1", "B" => v"1", "D" => v"1",
        "E" => v"1", "F" => v"1"
    )
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require F and D; force lower D version -> must not bring down F version
    reqs_data = Any[
        ["F", "*"],
        ["D", "1"],
    ]
    want_data = Dict(
        "A" => v"3", "B" => v"2", "C" => v"2",
        "D" => v"1", "E" => v"1", "F" => v"2"
    )
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require F and C; force lower C version -> must bring down F and A versions
    reqs_data = Any[
        ["F", "*"],
        ["C", "1"],
    ]
    want_data = Dict(
        "A" => v"2", "B" => v"2", "C" => v"1",
        "D" => v"2", "E" => v"1", "F" => v"1"
    )
    @test resolve_tst(deps_data, reqs_data, want_data)

    VERBOSE && @info("SCHEME 10")
    ## DEPENDENCY SCHEME 10: FIVE PACKAGES, SAME AS SCHEMES 5 + 1, UNCONNECTED
    deps_data = Any[
        ["A", v"1", "B", "2-*"],
        ["A", v"1", "C", "2-*"],
        ["A", v"2", "B", "1"],
        ["A", v"2", "C", "1"],
        ["B", v"1", "C", "2-*"],
        ["B", v"2", "C", "2-*"],
        ["C", v"1"],
        ["C", v"2"],
        ["D", v"1", "E", "1-*"],
        ["D", v"2", "E", "2-*"],
        ["E", v"1"],
        ["E", v"2"],
    ]

    @test sanity_tst(deps_data, [("A", v"2")])
    @test sanity_tst(deps_data, pkgs = ["B"])
    @test sanity_tst(deps_data, pkgs = ["D"])
    @test sanity_tst(deps_data, pkgs = ["E"])
    @test sanity_tst(deps_data, pkgs = ["B", "D"])

    # require A, any version (must use the highest non-inconsistent)
    reqs_data = Any[
        ["A", "*"],
    ]
    want_data = Dict("A" => v"1", "B" => v"2", "C" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require just D: must bring in E
    reqs_data = Any[
        ["D", "*"],
    ]
    want_data = Dict("D" => v"2", "E" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)


    # require A and D, must be the merge of the previous two cases
    reqs_data = Any[
        ["A", "*"],
        ["D", "*"],
    ]
    want_data = Dict("A" => v"1", "B" => v"2", "C" => v"2", "D" => v"2", "E" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)


    VERBOSE && @info("SCHEME 11")
    ## DEPENDENCY SCHEME 11: FOUR PACKAGES, WITH AN INCONSISTENCY
    ## ref Pkg.jl issue #2740
    deps_data = Any[
        ["A", v"1", "C", "1"],
        ["A", v"2", "C", "2"],
        ["A", v"2", "D", "1"],
        ["B", v"1", "D", "1"],
        ["B", v"2", "D", "2"],
        ["C", v"1", "D", "1"],
        ["C", v"1", "B", "1"],
        ["C", v"2", "D", "2"],
        ["C", v"2", "B", "2"],
        ["D", v"1"],
        ["D", v"2"],
    ]

    @test sanity_tst(deps_data, [("A", v"2")])

    # require A & B, any version (must use the highest non-inconsistent)
    reqs_data = Any[
        ["A", "*"],
        ["B", "*"],
    ]
    want_data = Dict("A" => v"1", "B" => v"1", "C" => v"1", "D" => v"1")
    @test resolve_tst(deps_data, reqs_data, want_data)


    VERBOSE && @info("SCHEME 12")
    ## DEPENDENCY SCHEME 12: TWO PACKAGES, DAG, WEAK DEPENDENCY
    deps_data = Any[
        ["A", v"1", "B", "1-*", :weak],
        ["A", v"2", "B", "2-*", :weak],
        ["B", v"1"],
        ["B", v"2"],
    ]

    @test sanity_tst(deps_data)
    @test sanity_tst(deps_data, pkgs = ["A", "B"])
    @test sanity_tst(deps_data, pkgs = ["B"])
    @test sanity_tst(deps_data, pkgs = ["A"])

    # require just B
    reqs_data = Any[
        ["B", "*"],
    ]
    want_data = Dict("B" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require just A
    reqs_data = Any[
        ["A", "*"],
    ]
    want_data = Dict("A" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require A and B
    reqs_data = Any[
        ["A", "*"],
        ["B", "*"],
    ]
    want_data = Dict("A" => v"2", "B" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require A and B, invompatible versions
    reqs_data = Any[
        ["A", "2-*"],
        ["B", "1"],
    ]
    @test_throws ResolverError resolve_tst(deps_data, reqs_data, want_data)


    VERBOSE && @info("SCHEME 13")
    ## DEPENDENCY SCHEME 13: LIKE 9 (SIX PACKAGES, DAG), WITH SOME WEAK DEPENDENCIES
    deps_data = Any[
        ["A", v"1"],
        ["A", v"2"],
        ["A", v"3"],
        ["B", v"1", "A", "1"],
        ["B", v"2", "A", "*"],
        ["C", v"1", "A", "2", :weak],
        ["C", v"2", "A", "2-*"],
        ["D", v"1", "B", "1-*"],
        ["D", v"2", "B", "2-*", :weak],
        ["E", v"1", "D", "*"],
        ["F", v"1", "A", "1-2"],
        ["F", v"1", "E", "*"],
        ["F", v"2", "C", "2-*"],
        ["F", v"2", "E", "*"],
    ]

    @test sanity_tst(deps_data)

    # require just F
    reqs_data = Any[
        ["F", "*"],
    ]
    want_data = Dict(
        "A" => v"3", "C" => v"2",
        "D" => v"2", "E" => v"1", "F" => v"2"
    )
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require just F, lower version
    reqs_data = Any[
        ["F", "1"],
    ]
    want_data = Dict(
        "A" => v"2", "D" => v"2",
        "E" => v"1", "F" => v"1"
    )
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require F and B; force lower B version -> must bring down F, A, and D versions too
    reqs_data = Any[
        ["F", "*"],
        ["B", "1"],
    ]
    want_data = Dict(
        "A" => v"1", "B" => v"1", "D" => v"1",
        "E" => v"1", "F" => v"1"
    )
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require F and D; force lower D version -> must not bring down F version, and bring in B
    reqs_data = Any[
        ["F", "*"],
        ["D", "1"],
    ]
    want_data = Dict(
        "A" => v"3", "B" => v"2", "C" => v"2",
        "D" => v"1", "E" => v"1", "F" => v"2"
    )
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require F and C; force lower C version -> must bring down F and A versions
    reqs_data = Any[
        ["F", "*"],
        ["C", "1"],
    ]
    want_data = Dict(
        "A" => v"2", "C" => v"1",
        "D" => v"2", "E" => v"1", "F" => v"1"
    )
    @test resolve_tst(deps_data, reqs_data, want_data)


    VERBOSE && @info("SCHEME 14")
    ## DEPENDENCY SCHEME 14: A NASTY GRAPH WITH A LOCAL OPTIMUM
    ## (REDUCED VERSION OF REALISTIC SCHEME 17 BELOW, ref Pkg.jl issue #3232)
    deps_data = Any[
        ["A", v"1", "X", "*"],
        ["B", v"1"],
        ["B", v"2"],
        ["C", v"1"],
        ["C", v"2", "G", "2"],
        ["C", v"2", "H", "*"],
        ["D", v"1"],
        ["D", v"2", "C", "*"],
        ["Y", v"0.1"],
        ["Y", v"0.2.1", "B", "1"],
        ["Y", v"0.2.2"],
        ["X", v"0.1", "Y", "0.1"],
        ["X", v"0.2", "Y", "0.2"],
        ["E", v"1", "X", "0.1"],
        ["F", v"1", "I", "1"],
        ["G", v"1", "E", "*"],
        ["G", v"2"],
        ["H", v"1", "B", "*"],
        ["H", v"1", "F", "*"],
        ["H", v"1", "I", "*"],
        ["I", v"1"],
        ["I", v"2"],
    ]

    @test sanity_tst(deps_data)

    # require A and D
    reqs_data = Any[
        ["A", "*"],
        ["D", "*"],
    ]
    want_data = Dict(
        "A" => v"1",
        "B" => v"2",
        "C" => v"2",
        "D" => v"2",
        "Y" => v"0.2.2",
        "X" => v"0.2",
        "F" => v"1",
        "G" => v"2",
        "H" => v"1",
        "I" => v"1",
    )
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require just D
    reqs_data = Any[
        ["D", "*"],
    ]
    want_data = Dict(
        "B" => v"2",
        "C" => v"2",
        "D" => v"2",
        "F" => v"1",
        "G" => v"2",
        "H" => v"1",
        "I" => v"1",
    )
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require just A
    reqs_data = Any[
        ["A", "*"],
    ]
    want_data = Dict(
        "A" => v"1",
        "Y" => v"0.2.2",
        "X" => v"0.2",
    )
    @test resolve_tst(deps_data, reqs_data, want_data)

    # require A, D, and lower version of Y
    reqs_data = Any[
        ["A", "*"],
        ["D", "*"],
        ["Y", "0.2.1"],
    ]
    want_data = Dict(
        "A" => v"1",
        "B" => v"1",
        "C" => v"2",
        "D" => v"2",
        "Y" => v"0.2.1",
        "X" => v"0.2",
        "F" => v"1",
        "G" => v"2",
        "H" => v"1",
        "I" => v"1",
    )
    @test resolve_tst(deps_data, reqs_data, want_data)


    VERBOSE && @info("SCHEME 15")
    ## DEPENDENCY SCHEME 15: A GRAPH WITH A WEAK DEPENDENCE
    ## (REDUCED VERSION OF A REALISTIC SCHEME, ref Pkg.jl issue #4030)
    deps_data = Any[
        ["A", v"1"],
        ["A", v"2", "C", "*"],
        ["B", v"1", "D", "1", :weak],
        ["C", v"1", "E", "*"],
        ["C", v"2", "E", "*"],
        ["C", v"2", "B", "1"],
        ["E", v"1", "D", "1"],
        ["E", v"2", "F", "1"],
        ["F", v"1", "D", "*"],
        ["D", v"1"],
        ["D", v"2"],
    ]

    @test sanity_tst(deps_data)

    reqs_data = Any[
        ["A", "*"],
    ]
    want_data = Dict(
        "A" => v"2",
        "B" => v"1",
        "C" => v"2",
        "D" => v"1",
        "E" => v"2",
        "F" => v"1",
    )
    @test resolve_tst(deps_data, reqs_data, want_data)

end

@testset "local optimality pass" begin
    VERBOSE && @info("SCHEME LOCAL OPTIMALITY")
    ## The local-optimality pass (`enforce_optimality!`) must not give up on a
    ## package when only its next version conflicts with an already bumped
    ## dependency while a later version would be fine.
    ## ref Pkg.jl issue #4783
    deps_data = Any[
        ["J", v"1", "M", "*"],
        ["J", v"1", "O", "1"],
        ["J", v"2", "M", "1"],
        ["J", v"2", "O", "*"],
        ["J", v"3", "M", "*"],
        ["J", v"3", "O", "*"],
        ["M", v"1"],
        ["M", v"2"],
        ["O", v"1"],
        ["O", v"2"],
    ]
    reqs_data = Any[
        ["J", "*"],
    ]
    graph = graph_from_data(deps_data)
    add_reqs!(graph, reqs_from_data(reqs_data, graph))
    simplify_graph!(graph)
    idx(p) = graph.data.pdict[pkguuid(p)]
    vidx(p, vn) = graph.data.vdict[idx(p)][vn]
    # a feasible but suboptimal configuration, as the maxsum solver may produce:
    # bumping J to v2 is blocked by M (already at its maximum), but J v3 is fine
    sol = copy(graph.spp)
    sol[idx("J")] = vidx("J", v"1")
    sol[idx("M")] = vidx("M", v"2")
    sol[idx("O")] = vidx("O", v"1")
    @test Resolve.verify_solution(sol, graph)
    Resolve.enforce_optimality!(sol, graph)
    @test sol[idx("J")] == vidx("J", v"3")
    @test sol[idx("M")] == vidx("M", v"2")
    @test sol[idx("O")] == vidx("O", v"2")

    want_data = Dict("J" => v"3", "M" => v"2", "O" => v"2")
    @test resolve_tst(deps_data, reqs_data, want_data)
    @testset "installing new dependency chains" begin
        deps_data = Any[
            ["A", v"1"],
            ["A", v"2", "S", "1"],
            ["A", v"2", "U", "1"],
            ["S", v"1", "C", "1"],
            ["U", v"1", "K", "*"],
            ["K", v"1", "C", "1"],
            ["K", v"2", "C", "2"],
            ["C", v"1"],
            ["C", v"2"],
        ]
        # S requires C v1, so K must also use v1. Choosing K v2 before
        # propagating S's requirement prevents the local walk from bumping A.
        for unrelated in (false, true)
            deps = copy(deps_data)
            reqs = Any[["A", "*"]]
            if unrelated
                # An unrelated component that cannot be solved by maximizing
                # all its required packages must not prevent the bump of A.
                append!(
                    deps, Any[
                        ["X", v"1", "Y", "2"], ["X", v"2", "Y", "1"],
                        ["Y", v"1"], ["Y", v"2"],
                    ]
                )
                append!(reqs, Any[["X", "*"], ["Y", "*"]])
            end
            graph = graph_from_data(deps)
            add_reqs!(graph, reqs_from_data(reqs, graph))
            simplify_graph!(graph)
            idx_chain = p -> graph.data.pdict[pkguuid(p)]
            vidx_chain = (p, v) -> graph.data.vdict[idx_chain(p)][v]
            sol = copy(graph.spp)
            sol[idx_chain("A")] = vidx_chain("A", v"1")
            if unrelated
                sol[idx_chain("X")] = vidx_chain("X", v"1")
                sol[idx_chain("Y")] = vidx_chain("Y", v"2")
            end
            @test Resolve.verify_solution(sol, graph)
            before = deepcopy(graph.gconstr)
            Resolve.enforce_optimality!(sol, graph)
            @test Resolve.verify_solution(sol, graph)
            for (p, v) in ["A" => v"2", "S" => v"1", "U" => v"1", "K" => v"1", "C" => v"1"]
                @test sol[idx_chain(p)] == vidx_chain(p, v)
            end
            if unrelated
                @test sol[idx_chain("X")] == vidx_chain("X", v"1")
                @test sol[idx_chain("Y")] == vidx_chain("Y", v"2")
            end
            @test graph.gconstr == before
            @test isempty(graph.solve_stack)
        end
        want_data = Dict("A" => v"2", "S" => v"1", "U" => v"1", "K" => v"1", "C" => v"1")
        @test resolve_tst(deps_data, Any[["A", "*"]], want_data)

        @testset "failed propagation restores the graph" for later_compatible in (false, true)
            deps = copy(deps_data)
            # A v2 is impossible: it requires K v2, which conflicts with S.
            # A v3 optionally permits the same consistent chain as above.
            append!(
                deps, Any[
                    ["A", v"2", "K", "2"],
                    ["A", v"3", "S", "1"],
                    ["A", v"3", "U", "1"],
                ]
            )
            later_compatible || push!(deps, ["A", v"3", "K", "2"])
            graph = graph_from_data(deps)
            add_reqs!(graph, reqs_from_data(Any[["A", "*"]], graph))
            # Leave the impossible candidate in the graph to exercise rollback.
            idx_rollback = p -> graph.data.pdict[pkguuid(p)]
            vidx_rollback = (p, v) -> graph.data.vdict[idx_rollback(p)][v]
            sol = copy(graph.spp)
            for p in graph.fix_inds
                sol[p] = findfirst(graph.gconstr[p])
            end
            sol[idx_rollback("A")] = vidx_rollback("A", v"1")
            @test Resolve.verify_solution(sol, graph)
            constr = graph.gconstr
            before = deepcopy(constr)
            ignored = graph.ignored
            before_ignored = copy(ignored)
            Resolve.enforce_optimality!(sol, graph)
            @test Resolve.verify_solution(sol, graph)
            @test sol[idx_rollback("A")] == vidx_rollback("A", later_compatible ? v"3" : v"1")
            @test graph.gconstr === constr && graph.gconstr == before
            @test graph.ignored === ignored && graph.ignored == before_ignored
            @test isempty(graph.solve_stack)
        end
    end

end

@testset "realistic" begin
    tmp = mktempdir()
    Pkg.PlatformEngines.unpack(joinpath(@__DIR__, "resolvedata.tar.gz"), tmp; verbose = false)

    VERBOSE && @info("SCHEME REALISTIC 1")
    ## DEPENDENCY SCHEME 15: A REALISTIC EXAMPLE
    ## ref Julia issue #21485

    include(joinpath(tmp, "resolvedata1.jl"))

    @test sanity_tst(ResolveData.deps_data, ResolveData.problematic_data)
    @test resolve_tst(ResolveData.deps_data, ResolveData.reqs_data, ResolveData.want_data)

    VERBOSE && @info("SCHEME REALISTIC 2")
    ## DEPENDENCY SCHEME 16: A LARGER, MORE DIFFICULT REALISTIC EXAMPLE
    ## ref Pkg.jl issue #1949

    include(joinpath(tmp, "resolvedata2.jl"))

    @test sanity_tst(ResolveData2.deps_data, ResolveData2.problematic_data)
    @test resolve_tst(ResolveData2.deps_data, ResolveData2.reqs_data, ResolveData2.want_data)

    VERBOSE && @info("SCHEME REALISTIC 3")
    ## DEPENDENCY SCHEME 17: AN EVEN LARGER, MORE DIFFICULT REALISTIC EXAMPLE
    ## ref Pkg.jl issue #3232

    include(joinpath(tmp, "resolvedata3.jl"))

    @test sanity_tst(ResolveData3.deps_data, ResolveData3.problematic_data)
    @test resolve_tst(ResolveData3.deps_data, ResolveData3.reqs_data, ResolveData3.want_data)

    VERBOSE && @info("SCHEME REALISTIC 4")
    ## DEPENDENCY SCHEME 18: AN UNSAT REALISTIC EXAMPLE IN WHICH THE RESOLVER HANGS FOR MINUTES
    ## The resolve_tst call is intended to fail (by timeout) with validate_versions=false
    ## ref Pkg.jl issue #3878

    include(joinpath(tmp, "resolvedata4.jl"))

    @test sanity_tst(ResolveData4.deps_data, ResolveData4.problematic_data)
    withenv("JULIA_PKG_RESOLVE_MAX_TIME" => 10) do
        @test_throws ResolverError resolve_tst(ResolveData4.deps_data, ResolveData4.reqs_data, ResolveData4.want_data)
    end
    withenv("JULIA_PKG_RESOLVE_MAX_TIME" => 1.0e-5) do
        # this test may fail if graph preprocessing or the greedy solver get better
        @test_throws ResolverTimeoutError resolve_tst(ResolveData4.deps_data, ResolveData4.reqs_data, ResolveData4.want_data; validate_versions = false)
    end

end

@testset "nasty" begin
    VERBOSE && @info("SCHEME NASTY")
    ## DEPENDENCY SCHEME 19: A NASTY CASE

    include("NastyGenerator.jl")
    deps_data, reqs_data, want_data, problematic_data = NastyGenerator.generate_nasty(5, 20, q = 20, d = 4, sat = true)

    @test sanity_tst(deps_data, problematic_data)
    @test resolve_tst(deps_data, reqs_data, want_data)

    deps_data, reqs_data, want_data, problematic_data = NastyGenerator.generate_nasty(5, 20, q = 20, d = 4, sat = false)

    @test sanity_tst(deps_data, problematic_data)
    @test_throws ResolverError resolve_tst(deps_data, reqs_data)
end

@testset "SAT resolver maximizes dependents before their dependencies" begin
    # Requiring `Root`, which depends on `Dist` and `Turing`: the newest `Turing`
    # only supports the older `Dist`. Maximizing `Dist` first (it sorts first by
    # name) would hold `Turing` back, but `Turing` can pull in `Dist`, so it goes
    # first and gets its newest version.
    SATResolve = Pkg.SATResolve
    VersionRange = Pkg.Versions.VersionRange
    uuid_to_name = Dict{UUID, String}()
    root, dist, turing = (storeuuid(p, uuid_to_name) for p in ("Root", "Dist", "Turing"))
    deps = Dict{UUID, Vector{Dict{VersionRange, Set{UUID}}}}(
        root => [Dict(VersionRange("1") => Set([dist, turing]))],
        dist => [Dict{VersionRange, Set{UUID}}()],
        turing => [Dict(VersionRange("1-2") => Set([dist]))],
    )
    compat = Dict{UUID, Vector{Dict{VersionRange, Dict{UUID, VersionSpec}}}}(
        root => [Dict{VersionRange, Dict{UUID, VersionSpec}}()],
        dist => [Dict{VersionRange, Dict{UUID, VersionSpec}}()],
        turing => [Dict(VersionRange("2") => Dict(dist => VersionSpec("1")))],
    )
    weak_deps = Dict{UUID, Vector{Dict{VersionRange, Set{UUID}}}}(u => [Dict{VersionRange, Set{UUID}}()] for u in keys(deps))
    weak_compat = Dict{UUID, Vector{Dict{VersionRange, Dict{UUID, VersionSpec}}}}(u => [Dict{VersionRange, Dict{UUID, VersionSpec}}()] for u in keys(deps))
    versions = Dict{UUID, Vector{VersionNumber}}(root => [v"1"], dist => [v"1", v"2"], turing => [v"1", v"2"])
    versions_per_registry = Dict{UUID, Vector{Set{VersionNumber}}}(u => [Set(vs)] for (u, vs) in versions)
    sol = SATResolve.resolve_versions(
        deps, compat, weak_deps, weak_compat, versions, versions_per_registry, uuid_to_name,
        Requires(root => VersionSpec()), Dict{UUID, Fixed}(), nothing, Dict{UUID, VersionNumber}()
    )
    @test sol == Dict(root => v"1", dist => v"1", turing => v"2")
end

@testset "SAT resolver names a dependency of a fixed package that has no versions (#4871)" begin
    # A dev'd `Foo` depending on the unregistered `NotRegistered`: the error
    # must name `NotRegistered`, not only report that `Foo` is uninstallable.
    SATResolve = Pkg.SATResolve
    VersionRange = Pkg.Versions.VersionRange
    uuid_to_name = Dict{UUID, String}()
    foo, notreg = (storeuuid(p, uuid_to_name) for p in ("Foo", "NotRegistered"))
    fixed = Dict(foo => Fixed(v"0.1.0", Requires(notreg => VersionSpec())))
    versions = Dict{UUID, Vector{VersionNumber}}(foo => [v"0.1.0"])
    err = try
        SATResolve.resolve_versions(
            Dict{UUID, Vector{Dict{VersionRange, Set{UUID}}}}(),
            Dict{UUID, Vector{Dict{VersionRange, Dict{UUID, VersionSpec}}}}(),
            Dict{UUID, Vector{Dict{VersionRange, Set{UUID}}}}(),
            Dict{UUID, Vector{Dict{VersionRange, Dict{UUID, VersionSpec}}}}(),
            versions, Dict{UUID, Vector{Set{VersionNumber}}}(), uuid_to_name,
            Requires(foo => VersionSpec()), fixed, nothing, Dict{UUID, VersionNumber}()
        )
    catch err
        err
    end
    @test err isa ResolverError
    msg = sprint(showerror, err)
    @test occursin("NotRegistered [$(string(notreg)[1:8])]: no versions are available", msg)
    @test occursin("required by Foo [$(string(foo)[1:8])]", msg)
end

@testset "Stdlib resolve smoketest" begin
    # All stdlibs should be installable and resolvable
    temp_pkg_dir() do dir
        Pkg.activate(temp = true)
        Pkg.add(map(x -> x.name, values(Pkg.Types.load_stdlib())))    # add all stdlibs
        iob = IOBuffer()
        Pkg.resolve(io = iob)
        str = String(take!(iob))
        @test occursin(r"No packages added to or removed from .*Project.toml", str)
        @test occursin(r"No packages added to or removed from .*Manifest.toml", str)
    end
end

@testset "ResolverError only shows colors when the io has color (#4006)" begin
    err = ResolverError("\e[38;5;4mExample [7876af07]\e[39m log:")
    @test sprint(showerror, err) == "Example [7876af07] log:"
    @test sprint(showerror, err; context = :color => true) == err.msg
end

end # module
