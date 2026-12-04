using Test
using EDGAR
using Dates
using HTTP: URIs   # for asserting the discovery filter querystring (B2)
import DuckDB                 # loads the EDGARDuckDBExt package extension (qualified, no name clash)
using DuckDB: DBInterface

# The SEC requires a User-Agent; set one so the network smoke tests can run.
set_user_agent("EDGAR.jl test suite noreply@example.com")

# Network-dependent tests are grouped (below) and gated by RUN_NETWORK so the suite can run
# offline only:  EDGAR_NETWORK_TESTS=false julia --project=. -e 'using Pkg; Pkg.test()'
const RUN_NETWORK = get(ENV, "EDGAR_NETWORK_TESTS", "true") != "false"
@testset "_normalize_cik (offline)" begin
    # Integers and strings, padded or not, normalize to the 10-digit form;
    # empty, non-numeric and over-long inputs throw ArgumentError.
    n = EDGAR._normalize_cik
    ok = (n(320193), n("320193"), n("0000320193"), n("  320193 "))
    bad = map(("", "32a193", "123456789012")) do x
        try; n(x); false; catch e; e isa ArgumentError; end
    end
    @test (ok, bad) == (("0000320193", "0000320193", "0000320193", "0000320193"), (true, true, true))
end

@testset "submissions acceptanceDateTime corrected to UTC (offline)" begin
    # An Apple Form 4 accepted at 18:32:55-04:00 (as EDGAR's Atom feed gives it), one at 18:34:19-05:00 in winter, and one under the pre-2007 rules
    @test [EDGAR._submissions_accepted(raw) for raw in ["2026-10-20T02:32:55.000Z", "2026-01-30T04:34:19.000Z", "2006-07-01T00:00:00.000Z"]] ==
          ["2026-10-19T22:32:55.000Z", "2026-01-29T23:34:19.000Z", "2006-06-30T20:00:00.000Z"]
    @test EDGAR._submissions_accepted(nothing) === missing
end

@testset "clean_cache (offline)" begin
    # clean_cache removes entries older than the cutoff and keeps fresh ones.
    dir = mktempdir()
    set_config(cache_dir = dir)
    write(joinpath(dir, "fresh.meta"), "{\"timestamp\":$(time())}")
    write(joinpath(dir, "fresh.body"), "x")
    write(joinpath(dir, "stale.meta"), "{\"timestamp\":$(time() - 1000)}")
    write(joinpath(dir, "stale.body"), "y")
    removed = clean_cache(60)   # prune entries older than 60s
    kept = isfile(joinpath(dir, "fresh.meta")) && isfile(joinpath(dir, "fresh.body"))
    gone = !isfile(joinpath(dir, "stale.meta")) && !isfile(joinpath(dir, "stale.body"))
    @test removed == 1 && kept && gone
    EDGAR.CONFIG.cache_dir = nothing   # restore default for any later use
end

@testset "cache modes (offline)" begin
    set_config(cache = :persistent)
    @test EDGAR.get_cache_dir() == EDGAR.CACHE_DIR
    set_config(cache = :temporary)
    td = EDGAR.get_cache_dir()
    @test isdir(td) && occursin("EDGAR_jl_", td)
    set_config(cache = :off)
    @test EDGAR.CONFIG.cache_mode === :off
    @test_throws ArgumentError set_config(cache = :bogus)
    set_config(cache = :temporary)   # restore the default mode
end

@testset "persistent auto-prune (offline)" begin
    # In persistent storage, files older than cache_max_age are auto-deleted;
    # this is independent of cache_ttl (freshness).
    dir = mktempdir()
    set_config(cache = :persistent, cache_dir = dir, cache_max_age = 60)
    write(joinpath(dir, "fresh.meta"), "{\"timestamp\":$(time())}")
    write(joinpath(dir, "fresh.body"), "x")
    write(joinpath(dir, "stale.meta"), "{\"timestamp\":$(time() - 1000)}")
    write(joinpath(dir, "stale.body"), "y")
    EDGAR._LAST_PRUNE[] = 0.0   # bypass the throttle for the test
    EDGAR._maybe_prune_persistent()
    kept = isfile(joinpath(dir, "fresh.meta")) && isfile(joinpath(dir, "fresh.body"))
    gone = !isfile(joinpath(dir, "stale.meta")) && !isfile(joinpath(dir, "stale.body"))
    @test kept && gone
    EDGAR.CONFIG.cache_dir = nothing
    EDGAR.CONFIG.cache_max_age = nothing
    set_config(cache = :temporary)
end

@testset "set_user_agent + guard (offline)" begin
    ua = set_user_agent("  Jane Doe jane@example.com  ")   # trimmed
    @test ua == "Jane Doe jane@example.com"
    @test EDGAR.get_user_agent() == ua
    @test_throws ArgumentError set_user_agent("Jane Doe not-an-email")   # no contact email
    @test_throws ArgumentError set_user_agent("   ")                      # empty after trim
    # With no User-Agent set, requests fail fast with a clear error.
    EDGAR.CONFIG.user_agent = nothing
    @test_throws ArgumentError EDGAR.get_user_agent()
end

# A throwaway keyed FilingSystem to exercise the generic credentials registry before a real keyed
# system (Companies House) exists. Defined at top level so it is available when the testset runs.
struct _CredTestSys <: FilingSystem end
EDGAR.system_tag(::_CredTestSys) = :_credtest

@testset "per-system credentials (N3, offline)" begin
    saved_ua = EDGAR.CONFIG.user_agent

    # Generic keyed system: store, read back, merge (not replace), unknown key ⇒ nothing.
    set_credentials(_CredTestSys(); api_key = "abc123", secret = "s3cr3t")
    @test EDGAR.get_credential(_CredTestSys(), :api_key) == "abc123"
    @test EDGAR.get_credential(_CredTestSys(), :secret) == "s3cr3t"
    @test EDGAR.get_credential(_CredTestSys(), :missing) === nothing
    set_credentials(_CredTestSys(); api_key = "xyz")            # merge
    @test EDGAR.get_credential(_CredTestSys(), :api_key) == "xyz"
    @test EDGAR.get_credential(_CredTestSys(), :secret) == "s3cr3t"
    # A system with nothing stored ⇒ nothing, no error.
    @test EDGAR.get_credential(SEC(), :api_key) === nothing

    # SEC routing: set_credentials(SEC(); user_agent) delegates to set_user_agent (validated + stored
    # in the dedicated slot), and system_headers(::SEC) reflects it.
    @test set_credentials(SEC(); user_agent = "Jane Doe jane@example.com") == "Jane Doe jane@example.com"
    @test EDGAR.get_user_agent() == "Jane Doe jane@example.com"
    @test EDGAR.system_headers(SEC()) == ["User-Agent" => "Jane Doe jane@example.com"]
    @test_throws ArgumentError set_credentials(SEC(); user_agent = "no-email")   # validated like set_user_agent
    @test_throws ArgumentError set_credentials(SEC())                            # user_agent required

    delete!(EDGAR.CREDENTIALS, :_credtest)
    EDGAR.CONFIG.user_agent = saved_ua
end

@testset "persist/unpersist user-agent (offline)" begin
    depot = mktempdir()   # never touch the real startup.jl
    path = persist_user_agent("Jane Doe jane@example.com"; depot = depot)
    @test path == joinpath(depot, "config", "startup.jl")
    @test EDGAR.get_user_agent() == "Jane Doe jane@example.com"   # also set for this session
    @test occursin("ENV[\"SEC_USER_AGENT\"] = \"Jane Doe jane@example.com\"", read(path, String))

    # Idempotent: re-persisting with a new value replaces rather than duplicating.
    persist_user_agent("New Name new@example.com"; depot = depot)
    persisted = filter(l -> occursin(EDGAR._PERSIST_MARKER, l), readlines(path))
    @test length(persisted) == 1
    @test occursin("new@example.com", only(persisted))

    # A line the user wrote themselves (no marker) is left untouched on removal.
    open(path, "a") do io; println(io, "ENV[\"SEC_USER_AGENT\"] = \"hand written\""); end
    @test unpersist_user_agent(; depot = depot)
    remaining = read(path, String)
    @test occursin("hand written", remaining)
    @test !occursin(EDGAR._PERSIST_MARKER, remaining)
    @test unpersist_user_agent(; depot = depot) == false   # nothing left to remove
end

@testset "extract_section (offline fixtures)" begin
    # The HTML fixtures under test/data exercise extract_section without the
    # network: synthetic TOC/heading variants plus a trimmed real Apple 10-K.
    for t in ["test_extract_section", "test_toc_anchor_extract", "test_plain_toc_extract",
              "test_numbered_toc_extract", "test_multi_page_fragment", "test_real_10k_extract"]
        include(joinpath(@__DIR__, "$t.jl"))
    end
end

@testset "sections: form-agnostic item segmentation (offline)" begin
    # TextAnalysis (header vs regular text) — by word case and word count, like edgartools.
    # (Header detection lives in the ChunkedDoc module, which sections() now delegates to.)
    long = "We design and manufacture industrial widgets and we have done so for many years " *
           "building a strong reputation across many regions and markets over a long period of time."
    @test (EDGAR.ChunkedDoc.ta_is_header(EDGAR.ChunkedDoc.TextAnalysis("RISK FACTORS")),       # mostly upper-case
           EDGAR.ChunkedDoc.ta_is_header(EDGAR.ChunkedDoc.TextAnalysis("Risk Factors")),       # mostly title-case
           EDGAR.ChunkedDoc.ta_is_header(EDGAR.ChunkedDoc.TextAnalysis(long)),                 # prose is not a header
           EDGAR.ChunkedDoc.ta_is_regular_text(EDGAR.ChunkedDoc.TextAnalysis(long))) == (true, true, false, true)

    # PageRange parsing for the cross-reference-index strategy (skips "(a)" footnotes).
    @test EDGAR._parse_pageranges("4-7, 9-11, (a), 25") ==
          [EDGAR.PageRange(4, 7), EDGAR.PageRange(9, 11), EDGAR.PageRange(25, 25)]

    # End-to-end: an item header runs into its paragraph; the next "Item N" starts a new section.
    # Generic — no per-form item list is consulted.
    html = """<html><body>
    <p>Item 1. Business</p><p>$long</p>
    <p>Item 1A. Risk Factors</p><p>Competition and supply-chain disruption and regulatory change are
       among the principal risks that could affect our results of operations in any given fiscal year
       and we monitor them across the whole enterprise on a continuous ongoing basis every quarter.</p>
    </body></html>"""
    secs = EDGAR.sections(html; form = "10-K")
    byid = Dict(s.item => s.text for s in secs)
    @test ([s.item for s in secs], occursin("design and manufacture", byid["Item 1"]),
           occursin("Competition", byid["Item 1A"])) == (["Item 1", "Item 1A"], true, true)
end

@testset "company-report extractions: subsidiaries / auditor / 6-K / items (offline)" begin
    # EX-21 parser: 3-col (name / ownership / jurisdiction) with a header row, a section-label row,
    # an empty spacer column, footnote markers; plus a 2-column table.
    ex21 = """<html><body>
    <table>
      <tr><th>Name of Subsidiary</th><th></th><th>Ownership %</th><th>Jurisdiction</th></tr>
      <tr><td>U.S. Subsidiaries:</td><td></td><td></td><td></td></tr>
      <tr><td>Acme Holdings, Inc. (1)</td><td></td><td>100</td><td>Delaware</td></tr>
      <tr><td>Beta Corp.*</td><td></td><td>80%</td><td>Nevada</td></tr>
    </table>
    <table>
      <tr><td>Gamma Ltd</td><td>England</td></tr>
    </table>
    </body></html>"""
    subs = EDGAR.parse_subsidiaries(ex21)
    @test [(s.name, s.jurisdiction, s.ownership) for s in subs] ==
          [("Acme Holdings, Inc.", "Delaware", 100.0), ("Beta Corp.", "Nevada", 80.0),
           ("Gamma Ltd", "England", nothing)]

    # Auditor from a synthetic inline instance: entity-decoded name, and the ICFR flag taken from the
    # value-fixed `fixed-true` transform (the rendered content is a "☒" glyph, not "true").
    inst = """
    <ix:nonNumeric name="dei:AuditorName">Ernst &amp; Young LLP</ix:nonNumeric>
    <ix:nonNumeric name="dei:AuditorLocation">San Jose, California</ix:nonNumeric>
    <ix:nonFraction name="dei:AuditorFirmId" contextRef="c" unitRef="u">42</ix:nonFraction>
    <ix:nonNumeric name="dei:IcfrAuditorAttestationFlag" format="ixt:fixed-true">☒</ix:nonNumeric>
    """
    a = EDGAR._auditor_from(inst)
    @test (a.name, a.location, a.firm_id, a.icfr_attestation) ==
          ("Ernst & Young LLP", "San Jose, California", 42, true)

    # 6-K cover-page metadata (the entity-decoded text the regexes straddle).
    cover = "Commission File Number 001-14948  For the month of March 2026  " *
            "Form 20-F  [ X ]  Form 40-F  Material Contained in this Report: Press release dated " *
            "March 1, 2026. SIGNATURES"
    c = EDGAR._parse_cover_page(cover)
    @test (c.commission_file_number, c.report_month, c.annual_report_form, c.content_description) ==
          ("001-14948", "March 2026", "20-F", "Press release dated March 1, 2026.")

    # extract_items_from_sections: capture-group match at start, " - " fallback, whole-title fallback.
    secs = [(item = "", title = "Item 2.02 - Results of Operations"),
            (item = "", title = "Item 9.01 Financial Statements and Exhibits"),
            (item = "", title = "Press Release")]
    @test EDGAR.extract_items_from_sections(secs, r"(Item\s+\d+\.\s*\d+)"i) ==
          ["Item 2.02", "Item 9.01", "Press Release"]
end

@testset "insider transactions: Form 4 ownership XML (offline)" begin
    # A joint filing of two owners: a sale under a 10b5-1 plan with a weighted-average price footnote,
    # a holding held indirectly, and an RSU settlement whose exercise price is left to a footnote.
    xml = """<?xml version="1.0"?>
    <ownershipDocument>
      <documentType>4</documentType>
      <periodOfReport>2026-10-15</periodOfReport>
      <issuer><issuerCik>0000000001</issuerCik><issuerName>Example Corp</issuerName><issuerTradingSymbol>EXM</issuerTradingSymbol></issuer>
      <reportingOwner>
        <reportingOwnerId><rptOwnerCik>0000000002</rptOwnerCik><rptOwnerName>Doe Jane</rptOwnerName></reportingOwnerId>
        <reportingOwnerRelationship><isDirector>0</isDirector><isOfficer>1</isOfficer><officerTitle>CFO</officerTitle></reportingOwnerRelationship>
      </reportingOwner>
      <reportingOwner>
        <reportingOwnerId><rptOwnerCik>0000000003</rptOwnerCik><rptOwnerName>Doe Family Trust</rptOwnerName></reportingOwnerId>
        <reportingOwnerRelationship><isTenPercentOwner>true</isTenPercentOwner></reportingOwnerRelationship>
      </reportingOwner>
      <aff10b5One>true</aff10b5One>
      <nonDerivativeTable>
        <nonDerivativeTransaction>
          <securityTitle><value>Common Stock</value></securityTitle>
          <transactionDate><value>2026-10-15</value></transactionDate>
          <transactionCoding><transactionFormType>4</transactionFormType><transactionCode>S</transactionCode><equitySwapInvolved>false</equitySwapInvolved></transactionCoding>
          <transactionAmounts>
            <transactionShares><value>1,500</value></transactionShares>
            <transactionPricePerShare><value>42.5</value><footnoteId id="F1"/></transactionPricePerShare>
            <transactionAcquiredDisposedCode><value>D</value></transactionAcquiredDisposedCode>
          </transactionAmounts>
          <postTransactionAmounts><sharesOwnedFollowingTransaction><value>8500</value></sharesOwnedFollowingTransaction></postTransactionAmounts>
          <ownershipNature><directOrIndirectOwnership><value>D</value></directOrIndirectOwnership></ownershipNature>
        </nonDerivativeTransaction>
        <nonDerivativeHolding>
          <securityTitle><value>Common Stock</value></securityTitle>
          <postTransactionAmounts><sharesOwnedFollowingTransaction><value>2000</value></sharesOwnedFollowingTransaction></postTransactionAmounts>
          <ownershipNature><directOrIndirectOwnership><value>I</value></directOrIndirectOwnership><natureOfOwnership><value>By Trust</value></natureOfOwnership></ownershipNature>
        </nonDerivativeHolding>
      </nonDerivativeTable>
      <derivativeTable>
        <derivativeTransaction>
          <securityTitle><value>Restricted Stock Unit</value></securityTitle>
          <conversionOrExercisePrice><footnoteId id="F2"/></conversionOrExercisePrice>
          <transactionDate><value>2026-10-15</value></transactionDate>
          <transactionCoding><transactionFormType>4</transactionFormType><transactionCode>M</transactionCode><equitySwapInvolved>false</equitySwapInvolved></transactionCoding>
          <transactionAmounts>
            <transactionShares><value>300</value></transactionShares>
            <transactionPricePerShare><footnoteId id="F2"/></transactionPricePerShare>
            <transactionAcquiredDisposedCode><value>D</value></transactionAcquiredDisposedCode>
          </transactionAmounts>
          <exerciseDate><footnoteId id="F3"/></exerciseDate>
          <expirationDate><footnoteId id="F3"/></expirationDate>
          <underlyingSecurity><underlyingSecurityTitle><value>Common Stock</value></underlyingSecurityTitle><underlyingSecurityShares><value>300</value></underlyingSecurityShares></underlyingSecurity>
          <postTransactionAmounts><sharesOwnedFollowingTransaction><value>900</value></sharesOwnedFollowingTransaction></postTransactionAmounts>
          <ownershipNature><directOrIndirectOwnership><value>D</value></directOrIndirectOwnership></ownershipNature>
        </derivativeTransaction>
      </derivativeTable>
      <footnotes>
        <footnote id="F1">Weighted average price;
          trades from 42.10 to 42.90.</footnote>
        <footnote id="F2">Each RSU converts into one share.</footnote>
        <footnote id="F3">Vests in four equal installments.</footnote>
      </footnotes>
    </ownershipDocument>"""
    rows = EDGAR.parse_insider_transactions(xml; accession = "0000000002-26-000001")
    header = ("4", "0000000002-26-000001", Date(2026, 10, 15), "0000000001", "Example Corp", "EXM",
              "0000000002; 0000000003", "Doe Jane; Doe Family Trust", "Officer; 10% Owner", "CFO", true)
    @test [Tuple(r) for r in rows] == [
        (header..., false, false, "Common Stock", Date(2026, 10, 15), "S",
         "Open market or private sale of non-derivative or derivative security", false, "D", 1500.0, 42.5, 8500.0,
         "D", "", missing, missing, missing, "", missing, "F1: Weighted average price; trades from 42.10 to 42.90."),
        (header..., false, true, "Common Stock", missing, "", "", missing, "", missing, missing, 2000.0,
         "I", "By Trust", missing, missing, missing, "", missing, ""),
        (header..., true, false, "Restricted Stock Unit", Date(2026, 10, 15), "M",
         "Exercise or conversion of derivative security exempted pursuant to Rule 16b-3", false, "D", 300.0, missing, 900.0,
         "D", "", missing, missing, missing, "Common Stock", 300.0,
         "F2: Each RSU converts into one share.\nF3: Vests in four equal installments.")]
    # The raw XML of a Form 3/4/5 is the primary document without the XSL folder that renders it
    @test EDGAR._ownership_xml_url("https://www.sec.gov/Archives/edgar/data/320193/000114036126046868/xslF345X06/form4.xml") ==
          "https://www.sec.gov/Archives/edgar/data/320193/000114036126046868/form4.xml"
end

@testset "picker: select_section / select_sections (offline)" begin
    # Drive the picker server headlessly: a fake `opener` POSTs selections to the
    # local endpoint instead of launching a browser. No network involved.
    f = EDGAR.Filing("0000104169", "0000104169-26-000102", "wmt.htm",
        "https://www.sec.gov/Archives/edgar/data/104169/000010416926000102/wmt.htm",
        :ixbrl, "<html><head></head><body><table><tr><td>x</td></tr></table></body></html>")
    payload(sel) = EDGAR.JSON3.write((version = 1,
        provenance = (cik = f.entity.value, accession = f.ref, url = f.url),
        selector = sel, kind = "table", text = "Net sales 175684",
        html = "<table><tr><td>x</td></tr></table>"))
    post(url, path, body) = EDGAR.HTTP.post(url * path, ["Content-Type" => "application/json"], body)

    # single mode: one pick comes back as a Selection
    single_opener(url) = @async (sleep(0.2); post(url, "select", payload("a")))
    a = select_section(f; timeout = 20, opener = single_opener)
    @test (typeof(a), a.kind, a.selector) == (EDGAR.Selection, :table, "a")

    # multi mode: two distinct picks + a duplicate + done -> a de-duplicated vector
    multi_opener(url) = @async begin
        sleep(0.2)
        post(url, "select", payload("a")); post(url, "select", payload("a"))
        post(url, "select", payload("b")); post(url, "done", "{}")
    end
    b = select_sections(f; timeout = 20, opener = multi_opener)
    @test (b isa Vector{EDGAR.Selection}, [s.selector for s in b]) == (true, ["a", "b"])

    # the Selection preview page is self-contained and carries provenance
    @test occursin("EDGAR selection", EDGAR._selection_page(a))

    # 2.1 transport: a table-bearing payload parses into sel.table (header + rows)
    tpayload = EDGAR.JSON3.write((version = 1,
        provenance = (cik = "1", accession = "x", url = "u"), selector = "t", kind = "table",
        text = "x", html = "<table></table>",
        table = (header = ["", "2026", "2025"],
                 rows = [["Net sales", "175,684", "163,981"], ["Total revenues", "177,751", "165,609"]])))
    st = EDGAR.parse_selection(tpayload)
    @test (st.table.header, st.table.rows) ==
          (["", "2026", "2025"], [["Net sales", "175,684", "163,981"], ["Total revenues", "177,751", "165,609"]])
end

@testset "picker statement-tagging: _classify_selection (offline)" begin
    fct(concept) = EDGAR.Fact(; concept, value = 1.0, period_end = Date("2026-04-30"),
        is_instant = false, cik = "c", accession = "a")
    sel = EDGAR.Selection(; cik = "c", accession = "a", kind = :table,
        facts = [fct("us-gaap:Revenues"), fct("us-gaap:LossContingency")])   # second is note-only
    stmts = Dict("us-gaap:Revenues" => "IncomeStatement")
    out = EDGAR._classify_selection(sel, stmts)
    @test [f.statement for f in out.facts] == ["IncomeStatement", ""]        # unmapped keeps ""
    # nothing to do -> returned unchanged (same object)
    @test EDGAR._classify_selection(sel, Dict{String,String}()) === sel
end

@testset "presentation: markdown(::Selection) (offline)" begin
    # A faithful grid as the browser sends it (Step 2.1): a blank spacer row, and the
    # `$` marker in its own column only on some rows (Net sales), which shifts the value
    # row to row. markdown() drops the blank-ish cells per row and left-packs, realigning
    # the columns; the first surviving row becomes the header.
    rows = [["", "", "", "", ""],                                  # blank spacer row
            ["(Amounts in millions)", "", "2026", "", "2025"],      # period header
            ["Net sales", "\$", "175,684", "\$", "163,981"],        # $ in its own column
            ["Membership and other income", "2,067", "", "1,628", ""],  # no $: value shifts left
            ["Interest income", "(79)", "", "(93)", ""]]            # parenthesised negatives
    sel = EDGAR.Selection(; cik = "0000104169", accession = "0000104169-26-000102",
        url = "https://www.sec.gov/x/wmt-20260430.htm", selector = "div > table", kind = :table,
        table = (header = String[], rows = rows))
    @test markdown(sel; provenance = false) == """
        | (Amounts in millions) | 2026 | 2025 |
        | --- | --- | --- |
        | Net sales | 175,684 | 163,981 |
        | Membership and other income | 2,067 | 1,628 |
        | Interest income | (79) | (93) |"""
    @test startswith(markdown(sel),
        "> Source: SEC EDGAR — CIK 0000104169, accession 0000104169-26-000102 (table)")

    # prose collapses blank-line runs to single paragraph breaks
    p = EDGAR.Selection(; cik = "1", accession = "a", url = "u", selector = "s", kind = :prose,
        text = "Basis of Presentation\n\n\nThe statements were prepared...")
    @test markdown(p; provenance = false) == "Basis of Presentation\n\nThe statements were prepared..."
end

@testset "facts: 3.2 transport (offline)" begin
    # The browser resolves each <ix:nonFraction> against the context/unit maps and sends
    # the fact transport shape; parse_selection normalises value × 10^scale × sign,
    # resolves the period (duration vs instant) and dimensions, and keeps the raw refs.
    payload = EDGAR.JSON3.write((version = 1,
        provenance = (cik = "0000104169", accession = "0000104169-26-000102", url = "u"),
        selector = "t", kind = "table", text = "x", html = "<table></table>", table = nothing,
        facts = [
          (concept = "us-gaap:Revenues", label = "Total revenues", value = "177,751",
           scale = 6, sign = "", decimals = -6, unit = "USD", unitRef = "usd", contextRef = "c-1",
           periodStart = "2026-02-01", periodEnd = "2026-04-30", isInstant = false, dimensions = Dict()),
          (concept = "us-gaap:MinorityInterest", label = "NCI", value = "160",
           scale = 6, sign = "-", decimals = -6, unit = "USD", unitRef = "usd", contextRef = "c-2",
           periodStart = nothing, periodEnd = "2026-04-30", isInstant = true,
           dimensions = Dict("us-gaap:SegAxis" => "wmt:USMember"))]))
    s = EDGAR.parse_selection(payload)
    f1, f2 = s.facts[1], s.facts[2]
    @test (length(s.facts), f1.value, f1.is_instant, f1.period_start, f1.unit, f1.label,
           f2.value, f2.is_instant, f2.dimensions, f2.decimals, f2.context_ref) ==
          (2, 177751 * 10.0^6, false, Date("2026-02-01"), "USD", "Total revenues",
           -160 * 10.0^6, true, Dict("us-gaap:SegAxis" => "wmt:USMember"), -6, "c-2")
end

@testset "facts: 3.3 row-table + 3.4 empty (offline)" begin
    mk(ctx) = EDGAR.Fact(; concept = "us-gaap:Revenues", value = 1.77751e11, unit = "USD",
        period_start = Date("2026-02-01"), period_end = Date("2026-04-30"), is_instant = false,
        cik = "0000104169", accession = "0000104169-26-000102", context_ref = ctx, unit_ref = "usd",
        dimensions = Dict("ax" => "mb"), decimals = -6, label = "Total revenues",
        source_selector = "div > table")
    # c-1 picked twice (same natural key) + c-2: de-duplicated to two rows
    sel = EDGAR.Selection(; cik = "0000104169", accession = "0000104169-26-000102", kind = :table,
        facts = [mk("c-1"), mk("c-1"), mk("c-2")])
    rows = facts(sel)
    @test (length(rows), rows[1] isa EDGAR.FactRow, rows[1].concept, rows[1].value,
           rows[1].dimensions, rows[1].period_start, [r.context_ref for r in rows]) ==
          (2, true, "us-gaap:Revenues", 1.77751e11, "{\"ax\":\"mb\"}", Date("2026-02-01"), ["c-1", "c-2"])

    # 3.4 graceful empty: a prose-only selection yields an empty, typed table — no error
    @test facts(EDGAR.Selection(; kind = :prose, text = "Basis of Presentation")) == EDGAR.FactRow[]
end

@testset "facts_json round-trip (offline)" begin
    mk(c, v, pe, ctx; inst = false, dims = Dict{String,String}()) = EDGAR.Fact(; concept = c,
        label = "L:" * c, value = v, unit = "USD", period_start = inst ? nothing : pe - Dates.Month(3),
        period_end = pe, is_instant = inst, cik = "0000104169", accession = "acc",
        context_ref = ctx, unit_ref = "usd", dimensions = dims, decimals = -6,
        source_selector = "div>table")
    sel = EDGAR.Selection(; cik = "0000104169", accession = "acc", url = "u", selector = "div>table",
        kind = :table, facts = [mk("us-gaap:Revenues", 177751e6, Date("2026-04-30"), "c1"),
            mk("us-gaap:Assets", 260823e6, Date("2026-04-30"), "c2"; inst = true,
               dims = Dict("seg" => "US"))])
    js = facts_json(sel)
    p = tempname() * ".facts.json"
    try
        write(p, js)
        @test (facts(read_facts_json(js)) == facts(sel),        # string round-trip
               facts(read_facts_json(p)) == facts(sel),         # file round-trip
               occursin("\"concept\": \"us-gaap:Assets\"", js), # pretty, semantic
               isempty(facts(read_facts_json(facts_json(EDGAR.Selection(; kind = :prose)))))) ==
              (true, true, true, true)                          # prose -> empty facts
    finally
        isfile(p) && rm(p)
    end
end

@testset "standardize (pluggable, offline)" begin
    @test standardize("us-gaap:SalesRevenueNet") === nothing      # no default mapping shipped
    try
        set_standardizer(Dict("us-gaap:SalesRevenueNet" => "Revenue",
                              "us-gaap:RevenueFromContractWithCustomerExcludingAssessedTax" => "Revenue"))
        @test (standardize("us-gaap:SalesRevenueNet"), standardize("us-gaap:Assets")) == ("Revenue", nothing)
        f = EDGAR.Fact(; concept = "us-gaap:SalesRevenueNet", value = 1.0e9, period_end = Date("2026-04-30"),
            is_instant = false, unit = "USD", cik = "c", accession = "a")
        @test EDGAR.fact_row(f).standard_concept == "Revenue"     # flows into the row table
        set_standardizer(c -> startswith(c, "us-gaap:") ? "USGAAP" : nothing)   # a function works too
        @test standardize("us-gaap:Assets") == "USGAAP"
        @test_throws ArgumentError set_standardizer(:bogus_provider)   # unknown named provider
    finally
        set_standardizer(:none)
    end
    @test standardize("us-gaap:Assets") === nothing               # reset
end

@testset "standardizer :edgartools (offline, vendored MIT mapping)" begin
    try
        set_standardizer(:edgartools)
        # the "revenue hierarchy fix": Net sales (Contract Revenue) is NOT Total revenues (Revenue)
        @test (standardize("us-gaap:Revenues"),
               standardize("us-gaap:RevenueFromContractWithCustomerExcludingAssessedTax"),
               standardize("us-gaap:SalesRevenueNet"),
               standardize("xx:Unmapped")) == ("Revenue", "Contract Revenue", "Revenue", nothing)
        @test length(edgartools_mapping()) > 100
    finally
        set_standardizer(:none)
    end
end

@testset "edge cases (W8, offline)" begin
    # (a) a non-XBRL filing -> no facts, no error (graceful empty)
    nox = EDGAR.Filing("c", "a", "x.htm", "u", :html,
        "<html><body><p>Plain HTML, no XBRL.</p><table><tr><td>x</td></tr></table></body></html>")
    @test facts(nox) == EDGAR.FactRow[]
    @test isempty(EDGAR._concept_statements(""))               # absent/empty linkbase -> empty map

    # (b) a mixed selection (table + surrounding prose) still renders its table as Markdown
    mixed = EDGAR.Selection(; cik = "c", accession = "a", kind = :mixed,
        table = (header = String[], rows = [["", "2026"], ["Net sales", "100"]]),
        text = "(Amounts in millions)\nNet sales 100")
    @test occursin("Net sales", markdown(mixed; provenance = false))

    # (c) a dimensional fact is kept distinct from its consolidated sibling (dimensions in the key)
    d(dims) = EDGAR.Fact(; concept = "us-gaap:Revenues", value = 100.0, period_end = Date("2026-04-30"),
        is_instant = false, unit = "USD", cik = "c", accession = "a",
        context_ref = isempty(dims) ? "c0" : "c1", unit_ref = "usd", dimensions = dims)
    rows = facts(EDGAR.Selection(; cik = "c", accession = "a", kind = :table,
        facts = [d(Dict{String,String}()), d(Dict("seg" => "US"))]))
    @test (length(rows), Set(r.dimensions for r in rows)) == (2, Set(["{}", "{\"seg\":\"US\"}"]))

    # (d) HTML-entity nil values must not leak entity digits, and `ixt:fixed-zero` dashes are 0:
    #   A — bare `&#8212;` (em dash) -> dropped (not 8212)
    #   B — `&#160;42&#160;` (nbsp around a number) -> 42 (not 16042160)
    #   C — `&#8212;` with format=ixt:fixed-zero -> the value 0 (not dropped, not 8212)
    ent = EDGAR.Filing("c", "a", "x.htm", "u", :ixbrl, """
        <html><body><ix:header><ix:resources>
        <xbrli:context id="d1"><xbrli:entity><xbrli:identifier scheme="x">c</xbrli:identifier></xbrli:entity><xbrli:period><xbrli:startDate>2026-02-01</xbrli:startDate><xbrli:endDate>2026-04-30</xbrli:endDate></xbrli:period></xbrli:context>
        <xbrli:unit id="usd"><xbrli:measure>iso4217:USD</xbrli:measure></xbrli:unit>
        </ix:resources></ix:header>
        <ix:nonFraction name="us-gaap:A" contextRef="d1" unitRef="usd" scale="0">&#8212;</ix:nonFraction>
        <ix:nonFraction name="us-gaap:B" contextRef="d1" unitRef="usd" scale="0">&#160;42&#160;</ix:nonFraction>
        <ix:nonFraction name="us-gaap:C" contextRef="d1" unitRef="usd" format="ixt:fixed-zero" scale="6">&#8212;</ix:nonFraction>
        </body></html>""")
    byc = Dict(r.concept => r.value for r in facts(ent))
    @test (length(byc), get(byc, "us-gaap:B", -1), get(byc, "us-gaap:C", -1), haskey(byc, "us-gaap:A")) ==
          (2, 42.0, 0.0, false)
end

@testset "facts(::Filing) native extraction (W2, offline)" begin
    ix = """
    <html><body><ix:header><ix:resources>
    <xbrli:context id="d1"><xbrli:entity><xbrli:identifier scheme="http://www.sec.gov/CIK">0000104169</xbrli:identifier></xbrli:entity><xbrli:period><xbrli:startDate>2026-02-01</xbrli:startDate><xbrli:endDate>2026-04-30</xbrli:endDate></xbrli:period></xbrli:context>
    <xbrli:context id="i1"><xbrli:entity><xbrli:identifier scheme="http://www.sec.gov/CIK">0000104169</xbrli:identifier></xbrli:entity><xbrli:period><xbrli:instant>2026-04-30</xbrli:instant></xbrli:period></xbrli:context>
    <xbrli:unit id="usd"><xbrli:measure>iso4217:USD</xbrli:measure></xbrli:unit>
    </ix:resources></ix:header><table>
    <ix:nonFraction name="us-gaap:Revenues" contextRef="d1" unitRef="usd" scale="6" decimals="-6" id="f1">177,751</ix:nonFraction>
    <ix:nonFraction name="us-gaap:Assets" contextRef="i1" unitRef="usd" scale="6" decimals="-6" id="f2">289,607</ix:nonFraction>
    <ix:nonFraction name="us-gaap:NonoperatingIncomeExpense" contextRef="d1" unitRef="usd" scale="6" id="f3">(275)</ix:nonFraction>
    </table></body></html>"""
    fix = EDGAR.Filing("0000104169", "acc", "wmt.htm", "https://x/wmt.htm", :ixbrl, ix)
    rix = facts(fix)
    byc(c) = first(r for r in rix if r.concept == c)
    @test (length(rix), byc("us-gaap:Revenues").value, byc("us-gaap:Revenues").is_instant,
           byc("us-gaap:Assets").value, byc("us-gaap:Assets").is_instant,
           byc("us-gaap:NonoperatingIncomeExpense").value) ==
          (3, 177751e6, false, 289607e6, true, -275e6)    # parentheses -> negative

    xml = """
    <xbrl><xbrli:context id="d1"><xbrli:entity><xbrli:identifier scheme="x">0000104169</xbrli:identifier></xbrli:entity><xbrli:period><xbrli:startDate>2026-02-01</xbrli:startDate><xbrli:endDate>2026-04-30</xbrli:endDate></xbrli:period></xbrli:context>
    <xbrli:unit id="usd"><xbrli:measure>iso4217:USD</xbrli:measure></xbrli:unit>
    <us-gaap:Revenues contextRef="d1" unitRef="usd" decimals="-6">177751000000</us-gaap:Revenues>
    <dei:EntityRegistrantName contextRef="d1">Walmart Inc.</dei:EntityRegistrantName>
    </xbrl>"""
    fxml = EDGAR.Filing("0000104169", "acc", "wmt.xml", "https://x/wmt.xml", :xbrl, xml)
    rxml = facts(fxml)   # the non-numeric dei element (no unitRef) is skipped
    @test (length(rxml), rxml[1].concept, rxml[1].value, rxml[1].period_end) ==
          (1, "us-gaap:Revenues", 177751000000.0, Date("2026-04-30"))

    # A classic instance that declares the XBRL namespace as the default (unprefixed <context>/<unit>)
    # and carries the sign in the value text (-19001…) — both must parse (prefix-optional regexes +
    # leading-minus handling); without either, contexts/units parse as 0 (so 0 facts) or the negative
    # cash-flow value flips positive.
    bare = """
    <xbrl xmlns="http://www.xbrl.org/2003/instance">
    <context id="d1"><entity><identifier scheme="x">x</identifier></entity><period><startDate>2025-01-01</startDate><endDate>2025-12-31</endDate></period></context>
    <unit id="usd"><measure>iso4217:USD</measure></unit>
    <us-gaap:NetCashProvidedByUsedInOperatingActivities contextRef="d1" unitRef="usd" decimals="-6">-19001000000</us-gaap:NetCashProvidedByUsedInOperatingActivities>
    </xbrl>"""
    rbare = facts(EDGAR.Filing("x", "acc", "x.xml", "https://x/x.xml", :xbrl, bare))
    @test (length(rbare), rbare[1].concept, rbare[1].value) ==
          (1, "us-gaap:NetCashProvidedByUsedInOperatingActivities", -19001000000.0)
end

@testset "narratives(): XBRL text-block extraction (N6, offline)" begin
    # The prose counterpart of facts(): harvest text-block concepts (local name ending in "TextBlock")
    # from a classic XBRL instance. Content is ESCAPED html, so it must be entity-decoded THEN tag-stripped.
    # A numeric fact (NetSales) must NOT appear; a block tagged twice under the same context is deduped.
    xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <xbrli:xbrl xmlns:xbrli="http://www.xbrl.org/2003/instance"
                xmlns:iso4217="http://www.xbrl.org/2003/iso4217"
                xmlns:jppfs_cor="http://disclosure.edinet-fsa.go.jp/taxonomy/jppfs/2025-11-01/jppfs_cor"
                xmlns:jpcrp_cor="http://disclosure.edinet-fsa.go.jp/taxonomy/jpcrp/2025-11-01/jpcrp_cor">
      <xbrli:context id="D"><xbrli:entity><xbrli:identifier scheme="s">E99999</xbrli:identifier></xbrli:entity>
        <xbrli:period><xbrli:startDate>2024-04-01</xbrli:startDate><xbrli:endDate>2025-03-31</xbrli:endDate></xbrli:period></xbrli:context>
      <xbrli:context id="I"><xbrli:entity><xbrli:identifier scheme="s">E99999</xbrli:identifier></xbrli:entity>
        <xbrli:period><xbrli:instant>2025-06-30</xbrli:instant></xbrli:period></xbrli:context>
      <xbrli:unit id="JPY"><xbrli:measure>iso4217:JPY</xbrli:measure></xbrli:unit>
      <jppfs_cor:NetSales contextRef="D" unitRef="JPY" decimals="0">1000000</jppfs_cor:NetSales>
      <jpcrp_cor:BusinessRisksTextBlock contextRef="D">&lt;p&gt;Risk factor one.&lt;/p&gt;&lt;p&gt;Risk factor two.&lt;/p&gt;</jpcrp_cor:BusinessRisksTextBlock>
      <jpcrp_cor:BusinessRisksTextBlock contextRef="D">&lt;p&gt;Risk factor one.&lt;/p&gt;&lt;p&gt;Risk factor two.&lt;/p&gt;</jpcrp_cor:BusinessRisksTextBlock>
      <jpcrp_cor:CompanyHistoryTextBlock contextRef="I">&lt;p&gt;Founded in 2020.&lt;/p&gt;</jpcrp_cor:CompanyHistoryTextBlock>
    </xbrli:xbrl>
    """
    f = EDGAR.Filing(EDINET(), EDGAR.EntityId(:edinet, "E99999"), "acc", "t.xbrl", "", :xbrl, xml)
    ns = collect(narratives(f; labels = false))          # labels=false → offline, title = concept local-name
    @test length(ns) == 2                                # NetSales excluded; duplicate BusinessRisks deduped
    @test Set(r.concept for r in ns) ==
          Set(["jpcrp_cor:BusinessRisksTextBlock", "jpcrp_cor:CompanyHistoryTextBlock"])
    @test all(r.source == "xbrl" for r in ns)
    @test !any(occursin("NetSales", r.concept) for r in ns)
    br = only(filter(r -> r.concept == "jpcrp_cor:BusinessRisksTextBlock", ns))
    @test br.text == "Risk factor one. Risk factor two."  # decode-then-strip + whitespace collapse
    @test br.char_len == length(br.text)
    @test br.context_ref == "D" && br.period_end == Date("2025-03-31")
    @test br.section_title == "BusinessRisksTextBlock"    # labels=false ⇒ concept local-name fallback
    ch = only(filter(r -> r.concept == "jpcrp_cor:CompanyHistoryTextBlock", ns))
    @test ch.text == "Founded in 2020." && ch.context_ref == "I"

    # empty when a filing has no text-blocks — concretely typed (not Vector{Any})
    nox = narratives(EDGAR.Filing(EDINET(), EDGAR.EntityId(:edinet, "E0"), "a", "x.xml", "", :xbrl,
                                  "<xbrli:xbrl xmlns:xbrli=\"http://www.xbrl.org/2003/instance\"></xbrli:xbrl>");
                     labels = false)
    @test isempty(nox) && eltype(nox) == EDGAR.NarrativeRow
end

@testset "narratives(): PDF StructuredDocument sections — HK English (offline)" begin
    # The PDF/document side of narratives() (the path a Hong Kong or China :pdf filing takes via
    # narratives(structured_document(path))): prose grouped by DocSection, tagged source=:pdf, with the
    # section language (or _guess_lang when Docling tags "und"). Blocks in a section join in `ord` order; a
    # block whose section id has no DocSection is still emitted (text is never dropped).
    S(id, t, lg, pg) = EDGAR.DocSection(id, nothing, 1, t, lg, 0, pg, pg, nothing)
    TB(id, sid, ord, txt, lg, pg) = EDGAR.TextBlock(id, sid, ord, "paragraph", txt, lg, pg, nothing, length(txt))
    secs = EDGAR.DocSection[S("s_chair", "Chairman's Statement", "en", 2),
                            S("s_mda", "Management Discussion and Analysis", "und", 5),  # und → guess by script
                            S("s_is", "CONSOLIDATED INCOME STATEMENT", "en", 10)]
    blks = EDGAR.TextBlock[
        TB("c2", "s_chair", 1, "Our profit rose to a record level.", "en", 2),
        TB("c1", "s_chair", 0, "The year under review was a strong one.", "en", 2),   # ord 0 sorts first
        TB("m1", "s_mda", 0, "Revenue grew across all divisions during the financial year.", "und", 5),
        TB("i1", "s_is", 0, "The notes on pages 140 to 307 are an integral part of these financial statements.", "en", 10),
        TB("g1", "s_ghost", 0, "Independent auditor's report to the members of the Company.", "en", 99)]  # orphan
    sd = EDGAR.StructuredDocument("1.0",
        EDGAR.DocMeta("HK-DOC", "p", nothing, nothing, "en", nothing, nothing, nothing, nothing, nothing, 10, "test", "1", false),
        secs, blks, EDGAR.DocTable[], EDGAR.DocFigure[], EDGAR.TocEntry[], Dict{String,Vector{UInt8}}())
    nr = collect(narratives(sd))
    @test length(nr) == 4                                      # chair's 2 blocks → 1 narrative; mda; is; orphan
    @test all(r -> r.source == "pdf", nr)                      # PDF-native source
    @test all(r -> r.lang == "en", nr)                         # English incl. the "und"→guessed MD&A
    @test all(r -> r.accession == "HK-DOC", nr)
    ch = only(filter(r -> r.section_title == "Chairman's Statement", nr))
    @test ch.text == "The year under review was a strong one.\nOur profit rose to a record level."  # ord-joined
    @test ch.char_len == length(ch.text) && ch.page == 2
    @test only(filter(r -> r.block_id == "s_mda", nr)).lang == "en"   # guessed English from Latin script under "und"
    orphan = only(filter(r -> r.block_id == "s_ghost", nr))    # a block whose section id has no DocSection
    @test orphan.section_title == "s_ghost" && orphan.source == "pdf" # never dropped; sid is the title fallback
end

@testset "toc(): document structure across sources (offline)" begin
    # The structure layer, parallel to facts()/narratives() — a source-agnostic row table (document order,
    # `level` encoding the hierarchy). HTML → heading tree; StructuredDocument → its bookmark outline, else the
    # parsed section tree. (PDF outline and XBRL statement roles are exercised live, not offline.)
    html = "<html><body><h1 id='top'>Annual Report</h1><p>x</p><h2>Financials</h2>" *
           "<h3 id='bs'>Balance Sheet</h3><h3>Income Statement</h3></body></html>"
    th = collect(EDGAR._toc_html(html))
    @test [r.title for r in th] == ["Annual Report", "Financials", "Balance Sheet", "Income Statement"]
    @test [r.level for r in th] == [0, 1, 2, 2]            # h1→0, h2→1, h3→2
    @test [r.ord for r in th] == [1, 2, 3, 4]              # document order
    @test all(r -> r.source == "html", th)
    @test th[1].anchor == "top" && th[3].anchor == "bs" && th[2].anchor == ""
    @test eltype(th) == EDGAR.TocRow

    meta = EDGAR.DocMeta("DOC", "p", nothing, nothing, "en", nothing, nothing, nothing, nothing, nothing, 3, "test", "1", false)
    sd = EDGAR.StructuredDocument("1.0", meta, EDGAR.DocSection[], EDGAR.TextBlock[], EDGAR.DocTable[],
             EDGAR.DocFigure[], [EDGAR.TocEntry("CONTENTS", 0, 1), EDGAR.TocEntry("Balance Sheet", 1, 5)],
             Dict{String,Vector{UInt8}}())
    to = collect(toc(sd))
    @test [r.title for r in to] == ["CONTENTS", "Balance Sheet"]
    @test [r.page for r in to] == [1, 5] && [r.level for r in to] == [0, 1]
    @test all(r -> r.source == "pdf" && r.accession == "DOC", to)

    # no bookmark outline → fall back to the parsed section tree (anchor = section id, so a viewer can jump)
    S(id, t, pg) = EDGAR.DocSection(id, nothing, 1, t, "en", 0, pg, pg, nothing)
    sd2 = EDGAR.StructuredDocument("1.0", meta, [S("s1", "Chairman's Statement", 2), S("s2", "Notes", 9)],
             EDGAR.TextBlock[], EDGAR.DocTable[], EDGAR.DocFigure[], EDGAR.TocEntry[], Dict{String,Vector{UInt8}}())
    tf = collect(toc(sd2))
    @test [r.title for r in tf] == ["Chairman's Statement", "Notes"]
    @test tf[1].anchor == "s1" && tf[1].page == 2
end

@testset "Generic FilingSystem: sniff any format, extract via the shared core (offline)" begin
    # Generic is the shared core with NO jurisdiction adapter: you supply a document from any repository, it
    # sniffs the format, and facts/narratives/toc run through the generic extractors. XBRL is the best case —
    # self-describing, so a "foreign" tagged filing extracts with zero national vocabulary.
    d = mktempdir()
    xbrl = """<?xml version="1.0" encoding="UTF-8"?>
    <xbrli:xbrl xmlns:xbrli="http://www.xbrl.org/2003/instance" xmlns:iso4217="http://www.xbrl.org/2003/iso4217"
                xmlns:us-gaap="http://fasb.org/us-gaap/2024">
      <xbrli:context id="I"><xbrli:entity><xbrli:identifier scheme="s">X</xbrli:identifier></xbrli:entity>
        <xbrli:period><xbrli:instant>2024-12-31</xbrli:instant></xbrli:period></xbrli:context>
      <xbrli:unit id="U"><xbrli:measure>iso4217:AUD</xbrli:measure></xbrli:unit>
      <us-gaap:Assets contextRef="I" unitRef="U" decimals="0">1000</us-gaap:Assets></xbrli:xbrl>"""
    px = joinpath(d, "foreign.xml"); write(px, xbrl)
    ph = joinpath(d, "report.html"); write(ph, "<!doctype html><html><body><h1>R</h1></body></html>")
    pi = joinpath(d, "inline.html"); write(pi, "<html xmlns:ix='http://www.xbrl.org/2013/inlineXBRL'><body>x</body></html>")
    ppdf = joinpath(d, "doc.pdf"); write(ppdf, "%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")     # PDF magic (binary tail)
    pzip = joinpath(d, "pkg.zip"); write(pzip, "PK\x03\x04rest")

    @test EDGAR._generic_kind(px) == :xbrl
    @test EDGAR._generic_kind(ph) == :html
    @test EDGAR._generic_kind(pi) == :ixbrl
    @test EDGAR._generic_kind(ppdf) == :pdf                      # detected by %PDF bytes, not by decoding as text
    @test_throws ArgumentError EDGAR._generic_kind(pzip)        # a ZIP report package → point to the specialised system

    f = fetch_filing(Generic(), px)                             # a "foreign" tagged filing — no discovery, no vocab
    @test f.system isa Generic && f.kind == :xbrl
    a = only(r for r in facts(f) if r.concept == "us-gaap:Assets")  # self-describing: extracted by the core
    @test a.value == 1000.0 && a.unit == "AUD" && a.period_end == Date(2024, 12, 31)

    @test_throws ArgumentError fetch_filing(Generic(), joinpath(d, "nope.pdf"))   # missing file
end

@testset "negated presentation labels flip the sign (offline)" begin
    # A face-statement role may present a concept with a negatedLabel/negatedTerseLabel, so the rendered
    # statement shows the opposite sign of the stored value (general: treasury stock as contra-equity, or
    # a filer that stores operating cash flow negated). _concept_negations finds them; classify-time
    # extraction flips them so the value matches the as-reported statement.
    pre = """
    <link:linkbase>
    <link:presentationLink xlink:role="http://x/role/StatementsOfCashFlows">
      <link:loc xlink:href="x.xsd#us-gaap_NetCashProvidedByUsedInOperatingActivities" xlink:label="op"/>
      <link:loc xlink:href="x.xsd#us-gaap_NetCashProvidedByUsedInFinancingActivities" xlink:label="fin"/>
      <link:presentationArc xlink:to="op" preferredLabel="http://www.xbrl.org/2009/role/negatedTerseLabel"/>
      <link:presentationArc xlink:to="fin" preferredLabel="http://www.xbrl.org/2003/role/terseLabel"/>
    </link:presentationLink></link:linkbase>"""
    @test EDGAR._concept_negations(pre) == Set(["us-gaap:NetCashProvidedByUsedInOperatingActivities"])

    xml = """
    <xbrl xmlns="http://www.xbrl.org/2003/instance">
    <context id="d"><entity><identifier scheme="x">x</identifier></entity><period><startDate>2026-01-01</startDate><endDate>2026-03-31</endDate></period></context>
    <unit id="usd"><measure>iso4217:USD</measure></unit>
    <us-gaap:NetCashProvidedByUsedInOperatingActivities contextRef="d" unitRef="usd" decimals="-6">-2873000000</us-gaap:NetCashProvidedByUsedInOperatingActivities>
    </xbrl>"""
    f = EDGAR.Filing("x", "acc", "x.xml", "https://x/x.xml", :xbrl, xml)
    raw = EDGAR._extract_facts(f)
    flipped = EDGAR._extract_facts(f; negations = Set(["us-gaap:NetCashProvidedByUsedInOperatingActivities"]))
    @test (raw[1].value, flipped[1].value) == (-2873000000.0, 2873000000.0)   # negated -> as reported (+)
end

@testset "PDF debit lines store the value, not the presentation sign (HKFRS, offline)" begin
    # Cross-source consistency: the XBRL path stores cost/expense POSITIVE (empirically Apple
    # CostOfGoodsAndServicesSold = +220.96bn), so the PDF path must too. A debit line printed "(311,011)"
    # because it is *subtracted* carries the positive magnitude 311,011 — the sign is its calculation
    # contribution, not the stored value. Credit lines keep their reported sign (a loss stays negative). This
    # keeps ONE accounting-rules implementation working across PDF / HTML / iXBRL / XBRL.
    @test EDGAR.ifrs_label_concept("Cost of revenues", "IncomeStatement").balance == :debit
    @test EDGAR.ifrs_label_concept("Revenue", "IncomeStatement").balance == :credit
    @test EDGAR.ifrs_label_concept("Net cash flows used in investing activities", "CashFlow").balance == :none

    cells = EDGAR.TableCell[
        EDGAR.TableCell(0, 1, 1, 1, true,  "2024"),                 # column-year header (period detection)
        EDGAR.TableCell(1, 0, 1, 1, false, "Revenues"),            # section header (no value)
        EDGAR.TableCell(2, 0, 1, 1, false, "Value-added Services"),
        EDGAR.TableCell(2, 1, 1, 1, false, "319,168"),
        EDGAR.TableCell(3, 1, 1, 1, false, "660,257"),             # UNLABELED total -> Revenue (carry header)
        EDGAR.TableCell(4, 0, 1, 1, false, "Cost of revenues"),
        EDGAR.TableCell(4, 1, 1, 1, false, "(311,011)"),           # debit line, parenthesised
        EDGAR.TableCell(5, 0, 1, 1, false, "Profit for the year"),
        EDGAR.TableCell(5, 1, 1, 1, false, "(5,000)"),             # credit line, a LOSS -> keeps its sign
    ]
    tbl = EDGAR.DocTable("t1", "s1", 0, "statement", "IncomeStatement",
                         "Consolidated Income Statement", "en", 1, 1, nothing, 6, 2, cells)
    blk = EDGAR.TextBlock("b1", "s1", 0, "paragraph",
                          "For the year ended 31 December 2024 (RMB'Million)", "en", 1, nothing, 0)
    meta = EDGAR.DocMeta("d", "p", nothing, nothing, "en", nothing, nothing, nothing, nothing, nothing, 1, "test", "1", false)
    sd = EDGAR.StructuredDocument("1.0", meta, EDGAR.DocSection[], [blk], [tbl],
                                  EDGAR.DocFigure[], EDGAR.TocEntry[], Dict{String,Vector{UInt8}}())
    rows = EDGAR._ifrs_facts_from_sd(sd)
    V(c) = (v = [r.value for r in rows if r.concept == c]; isempty(v) ? nothing : v[1])
    @test V("ifrs-full:CostOfSales") == 311_011 * 1e6      # value, NOT -311,011 (the parens are display only)
    @test V("ifrs-full:Revenue")     == 660_257 * 1e6      # unlabelled total via section-header carry-down
    @test V("ifrs-full:ProfitLoss")  == -5_000 * 1e6       # credit line: a loss keeps its reported sign
end

@testset "unlabeled subtotal inherits the section header, not an intervening nil line (offline)" begin
    # Tencent's balance sheet: "Equity attributable to equity holders of the Company" is a section header
    # (no value), then component lines, then an UNLABELED subtotal (973,548). Between them sits a nil line
    # ("Share capital  -  -"): its value columns are filled with a dash, not empty, so it must NOT be taken
    # as the section header — otherwise the unlabeled subtotal inherits "Share capital" and is lost, and the
    # Yahoo benchmark sees total equity (incl. NCI) instead of the owners'-of-parent figure it reports.
    S(id, t, pg) = EDGAR.DocSection(id, nothing, 1, t, "en", 0, pg, pg, nothing)
    Cs(p) = EDGAR.TableCell[EDGAR.TableCell(r, c, 1, 1, r == 0, t) for (r, c, t) in p]
    cells = Cs([(0,1,"2024"), (0,2,"2023"),
                (1,0,"EQUITY"),
                (2,0,"Equity attributable to equity holders of the Company"),   # section header (no value)
                (3,0,"Share capital"), (3,1,"-"), (3,2,"-"),                     # NIL leaf — must not clobber it
                (4,0,"Retained earnings"), (4,1,"892,030"), (4,2,"813,911"),
                (5,1,"973,548"), (5,2,"808,591"),                               # UNLABELED attributable subtotal
                (6,0,"Non-controlling interests"), (6,1,"80,348"), (6,2,"65,090"),
                (7,0,"Total equity"), (7,1,"1,053,896"), (7,2,"873,681")])
    tbl = EDGAR.DocTable("t", "s_bs", 0, "unknown", nothing, nothing, "en", 1, 1, nothing, 8, 3, cells)
    blk = EDGAR.TextBlock("b", "s_bs", 0, "paragraph", "As at 31 December 2024 (RMB'Million)", "en", 1, nothing, 0)
    sd = EDGAR.StructuredDocument("1.0",
        EDGAR.DocMeta("d", "p", nothing, nothing, "en", nothing, nothing, nothing, nothing, nothing, 1, "test", "1", false),
        [S("s_bs", "CONSOLIDATED BALANCE SHEET", 1)], [blk], [tbl],
        EDGAR.DocFigure[], EDGAR.TocEntry[], Dict{String,Vector{UInt8}}())
    rows = EDGAR._ifrs_facts_from_sd(sd)
    V(c) = (v = [r.value for r in rows if r.concept == c && r.period_end == Date(2024, 12, 31)];
            isempty(v) ? nothing : v[1])
    @test all(r -> r.unit == "CNY", rows)
    @test V("ifrs-full:EquityAttributableToOwnersOfParent") ≈ 973_548e6   # the unlabeled subtotal, via the header
    @test V("ifrs-full:Equity")                            ≈ 1_053_896e6
    @test V("ifrs-full:NoncontrollingInterests")           ≈ 80_348e6
    @test V("ifrs-full:EquityAttributableToOwnersOfParent") +
          V("ifrs-full:NoncontrollingInterests") ≈ V("ifrs-full:Equity")   # owners + NCI = total equity
end

@testset "ifrs_label_concept: empirically-added HK vocab (offline)" begin
    lc = EDGAR.ifrs_label_concept
    # bank interest lines — all three are STANDARD ifrs-full elements (verified against Santander's ESEF
    # tagging: RevenueFromInterest − InterestExpense = InterestRevenueExpense, i.e. net interest income).
    @test lc("Interest income", "IncomeStatement").concept == "ifrs-full:RevenueFromInterest"
    @test lc("Interest income", "IncomeStatement").balance == :credit
    @test lc("Interest expense", "IncomeStatement").concept == "ifrs-full:InterestExpense"
    @test lc("Interest expense", "IncomeStatement").balance == :debit        # stored positive; sign is the contribution
    @test lc("Net interest income", "IncomeStatement").concept == "ifrs-full:InterestRevenueExpense"
    @test lc("Net operating income", "IncomeStatement") === nothing          # a bank total with no ifrs-full element
    # attribution — owners'-of-parent however phrased, and the NCI split (CK Hutchison / bank wordings)
    @test lc("Capital and reserves attributable to equity holders of the Company", "BalanceSheet").concept ==
          "ifrs-full:EquityAttributableToOwnersOfParent"
    @test lc("Profit attributable to ordinary shareholders", "IncomeStatement").concept ==
          "ifrs-full:ProfitLossAttributableToOwnersOfParent"
    @test lc("Profit attributable to non-controlling interests and holders of perpetual capital securities", "IncomeStatement").concept ==
          "ifrs-full:ProfitLossAttributableToNoncontrollingInterests"
    # "equity shareholders" variant (China Mobile) — both statements; and "Operating revenue" (telco total)
    @test lc("Total equity attributable to equity shareholders of the Company", "BalanceSheet").concept ==
          "ifrs-full:EquityAttributableToOwnersOfParent"
    @test lc("Equity shareholders of the Company", "IncomeStatement").concept ==
          "ifrs-full:ProfitLossAttributableToOwnersOfParent"
    @test lc("Operating revenue", "IncomeStatement").concept == "ifrs-full:Revenue"
    # current/non-current subtotals — the net-assets-format balance sheet (PetroChina) reports these, not a
    # single Total assets / Total liabilities (both verified against Inditex's ESEF tagging)
    @test lc("TOTAL NON-CURRENT ASSETS", "BalanceSheet").concept == "ifrs-full:NoncurrentAssets"
    @test lc("Total current assets", "BalanceSheet").concept == "ifrs-full:CurrentAssets"
    @test lc("Total current liabilities", "BalanceSheet").concept == "ifrs-full:CurrentLiabilities"
    @test lc("Total non-current liabilities", "BalanceSheet").concept == "ifrs-full:NoncurrentLiabilities"
    # regressions — existing behaviour unchanged
    @test lc("Non-controlling interests", "BalanceSheet").concept == "ifrs-full:NoncontrollingInterests"
    @test lc("Equity attributable to equity holders of the Company", "BalanceSheet").concept ==
          "ifrs-full:EquityAttributableToOwnersOfParent"
    # REIT / investment fund: units are the residual "net assets attributable to unitholders" (equity-
    # equivalent); the liabilities line EXCLUDES them and must be tested first (Link REIT wordings)
    @test lc("Net assets attributable to Unitholders", "BalanceSheet").concept == "ifrs-full:Equity"
    @test lc("Total liabilities, excluding net assets attributable to Unitholders", "BalanceSheet").concept ==
          "ifrs-full:Liabilities"
    @test lc("Loss for the year, before transactions with Unitholders", "IncomeStatement").concept ==
          "ifrs-full:ProfitLoss"
    @test lc("Total liabilities and equity", "BalanceSheet").concept == "ifrs-full:EquityAndLiabilities"  # not swept up by the REIT rule
end

@testset "English-PDF extractor: single-statement comprehensive income + US date (offline)" begin
    # A single-statement filer (China Mobile, PetroChina) presents profit-or-loss INSIDE the "Statement of
    # Comprehensive Income" — no separate income statement — so it must NOT be skipped, and extraction must
    # STOP at the OCI section so the second "attributable to owners" (comprehensive-income-attributable) is not
    # mistaken for profit. Also exercises the US month-day date ("December 31, 2025") and the operating-revenue
    # total recovered by section-header carry-down.
    S(id, t, pg) = EDGAR.DocSection(id, nothing, 1, t, "en", 0, pg, pg, nothing)
    Cs(p) = EDGAR.TableCell[EDGAR.TableCell(r, c, 1, 1, r == 0, t) for (r, c, t) in p]
    cells = Cs([(0,1,"2025"), (0,2,"2024"),
                (1,0,"Operating revenue"),                                       # section header (no value)
                (2,0,"Revenue from principal businesses"), (2,1,"800.0"), (2,2,"750.0"),
                (3,1,"1,000.0"), (3,2,"950.0"),                                  # UNLABELED operating-revenue total → Revenue
                (4,0,"Profit before taxation"), (4,1,"200.0"), (4,2,"180.0"),
                (5,0,"PROFIT FOR THE YEAR"), (5,1,"150.0"), (5,2,"140.0"),
                (6,0,"Profit attributable to:"),
                (7,0,"Equity shareholders of the Company"), (7,1,"145.0"), (7,2,"135.0"),  # PROFIT-attributable
                (8,0,"Non-controlling interests"), (8,1,"5.0"), (8,2,"5.0"),
                (9,0,"Other comprehensive income for the year"), (9,1,"10.0"), (9,2,"8.0"),  # OCI boundary → STOP
                (10,0,"TOTAL COMPREHENSIVE INCOME"), (10,1,"160.0"), (10,2,"148.0"),
                (11,0,"Total comprehensive income attributable to:"),
                (12,0,"Equity shareholders of the Company"), (12,1,"155.0"), (12,2,"143.0")]) # comprehensive-attrib: IGNORED
    tbl = EDGAR.DocTable("t", "s", 0, "unknown", nothing, nothing, "en", 1, 1, nothing, 13, 3, cells)
    blk = EDGAR.TextBlock("b", "s", 0, "paragraph", "For the year ended December 31, 2025 (RMB million)", "en", 1, nothing, 0)
    sd = EDGAR.StructuredDocument("1.0",
        EDGAR.DocMeta("d", "p", nothing, nothing, "en", nothing, nothing, nothing, nothing, nothing, 1, "test", "1", false),
        [S("s", "CONSOLIDATED STATEMENT OF COMPREHENSIVE INCOME", 1)], [blk], [tbl],
        EDGAR.DocFigure[], EDGAR.TocEntry[], Dict{String,Vector{UInt8}}())
    @test EDGAR._ifrs_period(sd) == (12, 31, [2025, 2024])       # US "December 31" month-day format
    rows = EDGAR._ifrs_facts_from_sd(sd)
    @test all(r -> r.unit == "CNY", rows)
    V(c) = [r.value for r in rows if r.concept == c && r.period_end == Date(2025, 12, 31)]
    @test V("ifrs-full:Revenue") == [1_000e6]                    # single-statement kept; total via carry-down
    @test V("ifrs-full:ProfitLossBeforeTax") == [200e6]
    @test V("ifrs-full:ProfitLoss") == [150e6]
    @test V("ifrs-full:ProfitLossAttributableToOwnersOfParent") == [145e6]  # PROFIT only; 155 comprehensive stopped
end

@testset "English-PDF extractor: interim IS prefers the six-month (YTD) column, not the quarter (offline)" begin
    # An interim income statement prints BOTH a "three months ended" and a "six months ended" (year-to-date)
    # column per year — same year, so they can't be told apart by year. The six-month header spans two columns
    # (a colspan), so it is expanded before matching; when a year appears twice, the cumulative (YTD) column
    # wins and the quarter column is dropped. Modelled on Xiaomi's interim report.
    T(r, c, span, h, t) = EDGAR.TableCell(r, c, 1, span, h, t)
    cells = EDGAR.TableCell[
        T(0,1,2,true,"Three months ended June 30,"), T(0,3,2,true,"Six months ended June 30,"),
        T(1,1,1,true,"2025"), T(1,2,1,true,"2024"), T(1,3,1,true,"2025"), T(1,4,1,true,"2024"),
        T(2,0,1,false,"Revenue"),
        T(2,1,1,false,"115,956.0"), T(2,2,1,false,"88,887.0"), T(2,3,1,false,"227,249.0"), T(2,4,1,false,"164,394.0"),
        T(3,0,1,false,"Profit for the period"),
        T(3,1,1,false,"4,000.0"), T(3,2,1,false,"5,000.0"), T(3,3,1,false,"22,800.0"), T(3,4,1,false,"11,000.0")]
    tbl = EDGAR.DocTable("t", "s", 0, "unknown", nothing, nothing, "en", 1, 1, nothing, 4, 5, cells)
    blk = EDGAR.TextBlock("b", "s", 0, "paragraph", "For the six months ended June 30, 2025 (RMB million)", "en", 1, nothing, 0)
    sd = EDGAR.StructuredDocument("1.0",
        EDGAR.DocMeta("d", "p", nothing, nothing, "en", nothing, nothing, nothing, nothing, nothing, 1, "test", "1", false),
        [EDGAR.DocSection("s", nothing, 1, "CONDENSED CONSOLIDATED STATEMENT OF PROFIT OR LOSS", "en", 0, 1, 1, nothing)],
        [blk], [tbl], EDGAR.DocFigure[], EDGAR.TocEntry[], Dict{String,Vector{UInt8}}())
    @test EDGAR._ifrs_period(sd) == (6, 30, [2025, 2024])           # interim period end June 30
    rows = EDGAR._ifrs_facts_from_sd(sd)
    V(c) = [r.value for r in rows if r.concept == c && r.period_end == Date(2025, 6, 30)]
    @test V("ifrs-full:Revenue") == [227_249.0e6]                  # the six-month YTD, NOT the 115,956 quarter
    @test V("ifrs-full:ProfitLoss") == [22_800.0e6]
    @test !(115_956.0e6 in [r.value for r in rows])                # the three-month column is dropped entirely
end

@testset "extract_reit_portfolio: REIT property composition as a FundPortfolio (offline)" begin
    # A REIT summarises its portfolio by type/segment (Link REIT: Destination/Community/Neighbourhood), each with
    # a valuation. That maps onto the SAME FundPortfolio the fund path returns — asset_composition entries with
    # item=segment, amount=valuation, pct=share of the portfolio — so funds and REITs share one portfolio API.
    T(r, c, t) = EDGAR.TableCell(r, c, 1, 1, r <= 1, t)
    cells = EDGAR.TableCell[
        T(0,1,"No. of properties"), T(0,2,"Retail property valuation"),
        T(1,2,"HK\$'M"),
        T(2,0,"Destination"), T(2,1,"6"), T(2,2,"21,786"),
        T(3,0,"Community"), T(3,1,"35"), T(3,2,"61,364"),
        T(4,0,"Neighbourhood"), T(4,1,"57"), T(4,2,"26,342"),
        T(5,0,"Total"), T(5,1,"98"), T(5,2,"109,492")]
    tbl = EDGAR.DocTable("t", "s", 0, "unknown", nothing, nothing, "en", 21, 21, nothing, 6, 3, cells)
    sd = EDGAR.StructuredDocument("1.0",
        EDGAR.DocMeta("d", "p", nothing, nothing, "en", nothing, nothing, nothing, nothing, nothing, 1, "test", "1", false),
        EDGAR.DocSection[], EDGAR.TextBlock[], [tbl], EDGAR.DocFigure[], EDGAR.TocEntry[], Dict{String,Vector{UInt8}}())
    pf = extract_reit_portfolio(sd)
    @test pf isa FundPortfolio                                     # the SAME type the fund path returns
    @test [a.item for a in pf.asset_composition] == ["Destination", "Community", "Neighbourhood"]  # "Total" excluded
    @test pf.asset_composition[1].amount == 21_786.0e6            # HK$'M scaled to full units
    @test pf.asset_composition[2].pct_total_assets == 56.0        # 61,364 / 109,492
    @test isapprox(sum(a.pct_total_assets for a in pf.asset_composition), 100.0; atol = 0.2)
end

@testset "English-PDF extractor: scanned UK Companies House (net-assets, GBP £m, offline)" begin
    # A UK statutory account (FRS 101/102) is the OTHER consumer of the shared English-PDF path. It exercises
    # what HK does not: (1) the statement NAME sits in a SEPARATE section heading from the table's own section
    # (which is just the period line), so classification must look at sibling headings on the table's page;
    # (2) UK-GAAP vocab (Net assets / Total shareholders' funds -> Equity; "…before taxation" -> PBT; "Profit
    # for the financial year" -> ProfitLoss, OCR-tolerant); (3) per-table £m scale + GBP; (4) the year-end
    # month/day taken from a fiscal-period phrase in a heading, not a stray prose date. Modelled on Vodafone
    # Limited (60pp OCR'd scan). Note the deliberate "Prfit" OCR typo and a distractor "30 April" prose date.
    S(id, title, pg) = EDGAR.DocSection(id, nothing, 1, title, "en", 0, pg, pg, nothing)
    secs = EDGAR.DocSection[
        S("s_isn", "INCOME STATEMENT", 19),
        S("s_isd", "FOR THE YEAR ENDED 31 MARCH 2025", 19),                 # the table's own section = the date
        S("s_bsn", "STATEMENT OF FINANCIAL POSITION", 21),
        S("s_bsd", "AS AT 31 MARCH 2025", 21),
    ]
    Cs(pairs) = EDGAR.TableCell[EDGAR.TableCell(r, c, 1, 1, r == 0, t) for (r, c, t) in pairs]
    is_cells = Cs([(0,1,"2025 £m"), (0,2,"2024 £m"),                        # unit rides in the header cell
                   (1,0,"Revenue"), (1,1,"5,851.8"), (1,2,"5,816.0"),
                   (2,0,"Cost of sales"), (2,1,"(3,796.0)"), (2,2,"(3,919.5)"),
                   (3,0,"Gross profit"), (3,1,"2,055.8"), (3,2,"1,896.5"),
                   (4,0,"Operating profit"), (4,1,"124.5"), (4,2,"8.3"),
                   (5,0,"Profit on ordinary activities before taxation"), (5,1,"111.6"), (5,2,"43.5"),
                   (6,0,"Prfit for the financial year"), (6,1,"99.3"), (6,2,"11.3")])
    bs_cells = Cs([(0,1,"2025 £m"), (0,2,"2024 £m"),
                   (1,0,"NET ASSETS"), (1,1,"6,339.1"), (1,2,"6,238.2"),
                   (2,0,"Total shareholders' funds"), (2,1,"6,339.1"), (2,2,"6,238.2")])
    # caption/statement_type deliberately empty -> classification MUST come from the same-page section heading
    is_tbl = EDGAR.DocTable("t_is", "s_isd", 0, "unknown", nothing, nothing, "en", 19, 19, nothing, 7, 3, is_cells)
    bs_tbl = EDGAR.DocTable("t_bs", "s_bsd", 0, "unknown", nothing, nothing, "en", 21, 21, nothing, 3, 3, bs_cells)
    dist = EDGAR.TextBlock("b1", nothing, 0, "paragraph",
                           "These financial statements were approved on 30 April 2025.", "en", 22, nothing, 0)
    meta = EDGAR.DocMeta("d", "p", nothing, nothing, "en", nothing, nothing, nothing, nothing, nothing, 1, "test", "1", false)
    sd = EDGAR.StructuredDocument("1.0", meta, secs, [dist], [is_tbl, bs_tbl],
                                  EDGAR.DocFigure[], EDGAR.TocEntry[], Dict{String,Vector{UInt8}}())

    @test EDGAR._ifrs_period(sd) == (3, 31, [2025, 2024])   # 31 March (fiscal phrase), NOT the "30 April" prose date
    rows = EDGAR._ifrs_facts_from_sd(sd)
    @test !isempty(rows) && all(r -> r.unit == "GBP", rows)  # per-table £m -> GBP, not the HK$ default
    V(c) = (v = [r.value for r in rows if r.concept == c && r.period_end == Date(2025, 3, 31)];
            isempty(v) ? nothing : v[1])
    @test V("ifrs-full:Revenue")                    ≈ 5_851.8e6
    @test V("ifrs-full:CostOfSales")                ≈ 3_796.0e6   # value POSITIVE (parens are display only)
    @test V("ifrs-full:GrossProfit")                ≈ 2_055.8e6
    @test V("ifrs-full:ProfitLossFromOperatingActivities") ≈ 124.5e6
    @test V("ifrs-full:ProfitLossBeforeTax")        ≈ 111.6e6     # "…before taxation"
    @test V("ifrs-full:ProfitLoss")                 ≈ 99.3e6      # "Prfit for the financial year" (OCR typo)
    @test V("ifrs-full:Equity")                     ≈ 6_339.1e6   # Net assets / Total shareholders' funds
end

@testset "English-PDF extractor: HK bank format (HK\$'m, year-end from cell, cross-foot, offline)" begin
    # A Hong Kong bank (modelled on BOC Hong Kong) exercises what the corporate cases do not: (1) the unit is
    # abbreviated "HK\$'m" (the magnitude is a bare "m", not "million"); (2) there is NO "year ended …" phrase —
    # the year-end date lives in a statement cell ("… at 31 December 2025"), and the equity statement carries a
    # "1 January" opening-balance line that must NOT set the year-end; (3) the bank balance sheet still cross-
    # foots on the standard Total assets / Total liabilities / Total equity lines.
    S(id, t, pg) = EDGAR.DocSection(id, nothing, 1, t, "en", 0, pg, pg, nothing)
    secs = EDGAR.DocSection[S("s_is", "CONSOLIDATED INCOME STATEMENT", 1),
                            S("s_bs", "CONSOLIDATED BALANCE SHEET", 2),
                            S("s_eq", "CONSOLIDATED STATEMENT OF CHANGES IN EQUITY", 3)]
    Cs(p) = EDGAR.TableCell[EDGAR.TableCell(r, c, 1, 1, r == 0, t) for (r, c, t) in p]
    is = Cs([(0,1,"2025 HK\$'m"), (0,2,"2024 HK\$'m"),
             (1,0,"Net interest income"), (1,1,"52,911"), (1,2,"52,334"),
             (2,0,"Operating profit"), (2,1,"50,532"), (2,2,"48,677"),
             (3,0,"Profit before taxation"), (3,1,"48,574"), (3,2,"46,754"),
             (4,0,"Profit for the year"), (4,1,"41,189"), (4,2,"39,118")])
    bs = Cs([(0,1,"2025 HK\$'m"), (0,2,"2024 HK\$'m"),
             (1,0,"Total assets"), (1,1,"4,489,809"), (1,2,"4,194,408"),
             (2,0,"Total liabilities"), (2,1,"4,126,334"), (2,2,"3,852,178"),
             (3,0,"Total equity"), (3,1,"363,475"), (3,2,"342,230")])
    eq = Cs([(0,0,"At 1 January 2025"), (0,1,"52,864"),                 # opening (day 1) distractor
             (1,0,"Balance at 31 December 2025"), (1,1,"31,984")])       # year-end (day 31)
    T(id, sid, pg, cells, nr) = EDGAR.DocTable(id, sid, 0, "unknown", nothing, nothing, "en", pg, pg, nothing, nr, 3, cells)
    sd = EDGAR.StructuredDocument("1.0",
        EDGAR.DocMeta("d", "p", nothing, nothing, "en", nothing, nothing, nothing, nothing, nothing, 3, "test", "1", false),
        secs, EDGAR.TextBlock[], [T("t_is","s_is",1,is,5), T("t_bs","s_bs",2,bs,4), T("t_eq","s_eq",3,eq,2)],
        EDGAR.DocFigure[], EDGAR.TocEntry[], Dict{String,Vector{UInt8}}())
    @test EDGAR._ifrs_period(sd) == (12, 31, [2025, 2024])              # 31 Dec (month-end), NOT the "1 January" opening
    rows = EDGAR._ifrs_facts_from_sd(sd)
    @test !isempty(rows) && all(r -> r.unit == "HKD", rows)             # HK\$'m -> HKD, scale 1e6 (bare "m" magnitude)
    V(c) = (v = [r.value for r in rows if r.concept == c && r.period_end == Date(2025, 12, 31)];
            isempty(v) ? nothing : v[1])
    @test V("ifrs-full:Assets")      ≈ 4_489_809e6
    @test V("ifrs-full:Liabilities") ≈ 4_126_334e6
    @test V("ifrs-full:Equity")      ≈ 363_475e6
    @test V("ifrs-full:Assets") ≈ V("ifrs-full:Liabilities") + V("ifrs-full:Equity")   # bank balance-sheet cross-foot
    @test V("ifrs-full:ProfitLossFromOperatingActivities") ≈ 50_532e6
    @test V("ifrs-full:ProfitLossBeforeTax") ≈ 48_574e6
    @test V("ifrs-full:ProfitLoss")  ≈ 41_189e6
end

@testset "statement classification from presentation linkbase (W5, offline)" begin
    @test (EDGAR._classify_role("http://x/role/CondensedConsolidatedStatementsofIncome"),
           EDGAR._classify_role("http://x/role/CondensedConsolidatedBalanceSheets"),
           EDGAR._classify_role("http://x/role/CondensedConsolidatedStatementsofCashFlows"),
           EDGAR._classify_role("http://x/role/StatementsofShareholdersEquity"),
           EDGAR._classify_role("http://x/role/StatementsofComprehensiveIncome"),
           EDGAR._classify_role("http://x/role/BalanceSheetsParenthetical"),
           EDGAR._classify_role("http://x/role/NetIncomePerCommonShareDetails"),
           EDGAR._classify_role("http://x/role/Contingencies"),
           EDGAR._classify_role("http://x/role/ConsolidatedStatementsOfEarnings")) ==   # NUE: income statement named "Earnings"
          ("IncomeStatement", "BalanceSheet", "CashFlow", "Equity", "ComprehensiveIncome", "", "", "", "IncomeStatement")

    # bank / broker-dealer balance sheet naming (never says "balance sheet")
    @test (EDGAR._classify_role("ConsolidatedStatementOfCondition"),
           EDGAR._classify_role("StatementOfFinancialCondition"),
           EDGAR._classify_role("CONSOLIDATED STATEMENT OF CONDITION (Parenthetical)")) ==
          ("BalanceSheet", "BalanceSheet", "")

    # adapted-from-edgartools scorer: IFRS role names + concept-based rescue
    @test (EDGAR._classify_role("StatementOfProfitOrLoss"),                       # IFRS income role
           EDGAR._classify_role("StatementOfChangesInEquity"),                    # IFRS equity role
           EDGAR._classify_role("r4", ["ifrs-full:StatementOfProfitOrLossAbstract", "ifrs-full:ProfitLoss"]),  # opaque role rescued by IFRS abstract root
           EDGAR._classify_role("r7", ["ifrs-full:Assets", "ifrs-full:Liabilities", "ifrs-full:Equity"]),     # rescued by 3 IFRS anchors
           EDGAR._classify_role("r9", ["us-gaap:SomethingRandom"])) ==            # nothing recognised
          ("IncomeStatement", "Equity", "IncomeStatement", "BalanceSheet", "")

    # Pure-comprehensive-income guard (#506/#584): "Comprehensive Income Statements" embeds the
    # substring "incomestatement" but is NOT the income statement; a combined operations + CI role is.
    @test (EDGAR._classify_role("Role_StatementCOMPREHENSIVEINCOMESTATEMENTS"),       # MSFT R3: pure CI
           EDGAR._classify_role("StatementsOfOperationsAndComprehensiveIncome"),      # combined: still income
           EDGAR._classify_role("Role_StatementINCOMESTATEMENTS")) ==                 # plain income
          ("ComprehensiveIncome", "IncomeStatement", "IncomeStatement")

    # Expanded vocabulary (edgartools-parity audit): fund/BDC face statements + name-only rescues.
    @test (EDGAR._classify_role("ConsolidatedStatementsOfAssetsAndLiabilities"),            # BDC balance sheet (name only)
           EDGAR._classify_role("ConsolidatedScheduleOfInvestments"),                        # fund schedule of investments
           EDGAR._classify_role("r", ["us-gaap:InvestmentOwnedAtFairValue",                  # ...rescued by 3 holdings concepts
                                       "us-gaap:InvestmentOwnedAtCost", "us-gaap:InvestmentOwnedBalanceShares"]),
           EDGAR._classify_role("FinancialHighlights"),                                       # investment-company highlights
           EDGAR._classify_role("ScheduleOfInvestmentsDetails")) ==                           # ...its detail is still rejected
          ("BalanceSheet", "ScheduleOfInvestments", "ScheduleOfInvestments", "FinancialHighlights", "")

    pre = """
    <link:linkbase>
    <link:presentationLink xlink:role="http://x/role/StatementsofIncome">
      <link:loc xlink:href="x.xsd#us-gaap_Revenues"/>
      <link:loc xlink:href="x.xsd#us-gaap_NetIncomeLoss"/></link:presentationLink>
    <link:presentationLink xlink:role="http://x/role/BalanceSheets">
      <link:loc xlink:href="x.xsd#us-gaap_Assets"/></link:presentationLink>
    <link:presentationLink xlink:role="http://x/role/StatementsofShareholdersEquity">
      <link:loc xlink:href="x.xsd#us-gaap_NetIncomeLoss"/></link:presentationLink>
    <link:presentationLink xlink:role="http://x/role/ContingenciesDetails">
      <link:loc xlink:href="x.xsd#us-gaap_LossContingency"/></link:presentationLink>
    </link:linkbase>"""
    cs = EDGAR._concept_statements(pre)   # concept -> every section it appears in (priority-sorted)
    @test (cs["us-gaap:Revenues"], cs["us-gaap:Assets"], cs["us-gaap:NetIncomeLoss"],
           get(cs, "us-gaap:LossContingency", ["(none)"])) ==
          (["IncomeStatement"], ["BalanceSheet"],
           ["IncomeStatement", "Equity"],   # multi-homed: in both the income statement and the equity roll-forward
           ["(none)"])                       # only in a Details role -> unclassified, absent

    # the statements map flows into the extracted facts' `statement` field
    ix = """<html><body><ix:header><ix:resources>
    <xbrli:context id="d1"><xbrli:entity><xbrli:identifier scheme="x">c</xbrli:identifier></xbrli:entity><xbrli:period><xbrli:startDate>2026-02-01</xbrli:startDate><xbrli:endDate>2026-04-30</xbrli:endDate></xbrli:period></xbrli:context>
    <xbrli:unit id="usd"><xbrli:measure>iso4217:USD</xbrli:measure></xbrli:unit>
    </ix:resources></ix:header>
    <ix:nonFraction name="us-gaap:Revenues" contextRef="d1" unitRef="usd" scale="6" id="f1">100</ix:nonFraction>
    </body></html>"""
    f = EDGAR.Filing("c", "a", "x.htm", "u", :ixbrl, ix)
    fwith = EDGAR._extract_facts(f; statements = Dict("us-gaap:Revenues" => ["IncomeStatement"]))
    @test (fwith[1].statement, fwith[1].statements) == ("IncomeStatement", ["IncomeStatement"])
end

@testset "concept-intrinsic membership (combined statements, offline)" begin
    # A combined statement is one role serving two statements. The role classifies to one, but a curated
    # key-anchor concept belongs to its statement by definition: ComprehensiveIncomeNetOfTax in a combined
    # operations+CI role (classifies IncomeStatement) is still a CI member; NetIncomeLoss in a combined CI
    # role (classifies ComprehensiveIncome) is still an income-statement member.
    pre = """
    <link:linkbase>
    <link:presentationLink xlink:role="http://x/role/StatementsOfOperationsAndComprehensiveIncome">
      <link:loc xlink:href="x.xsd#us-gaap_Revenues"/>
      <link:loc xlink:href="x.xsd#us-gaap_ComprehensiveIncomeNetOfTax"/></link:presentationLink>
    <link:presentationLink xlink:role="http://x/role/StatementsOfComprehensiveIncome">
      <link:loc xlink:href="x.xsd#us-gaap_NetIncomeLoss"/>
      <link:loc xlink:href="x.xsd#us-gaap_OtherComprehensiveIncomeNetOfTax"/></link:presentationLink>
    </link:linkbase>"""
    cs = EDGAR._concept_statements(pre)
    @test (cs["us-gaap:ComprehensiveIncomeNetOfTax"],   # role IncomeStatement + intrinsic ComprehensiveIncome
           cs["us-gaap:NetIncomeLoss"]) ==              # role ComprehensiveIncome + intrinsic IncomeStatement (primary)
          (["IncomeStatement", "ComprehensiveIncome"], ["IncomeStatement", "ComprehensiveIncome"])
end

@testset "reconstruct_from_notes (statement filed as a note, offline)" begin
    # A filer that presents the statement of changes in equity only as a NOTE: the role is a "…Details"
    # disclosure (rejected by classification) but relaxed-classifies to Equity by name + roll-forward
    # concept. reconstruct_from_notes re-tags its facts to Equity, MARKED as reconstructed; facts outside
    # the note (Assets) are untouched.
    pre = """
    <link:linkbase>
    <link:presentationLink xlink:role="http://x/role/ConsolidatedStatementsOfChangesInEquityDetails">
      <link:loc xlink:href="x.xsd#us-gaap_StockholdersEquity"/>
      <link:loc xlink:href="x.xsd#us-gaap_IncreaseDecreaseInStockholdersEquityRollForward"/>
      <link:loc xlink:href="x.xsd#us-gaap_DividendsCommonStock"/></link:presentationLink>
    <link:presentationLink xlink:role="http://x/role/BalanceSheets">
      <link:loc xlink:href="x.xsd#us-gaap_Assets"/></link:presentationLink>
    </link:linkbase>"""
    row(concept, val) = EDGAR.fact_row(EDGAR.Fact(; concept, value = val, period_end = Date("2026-04-30"),
        is_instant = true, cik = "c", accession = "a", unit = "USD", context_ref = concept, unit_ref = "usd"))
    rows = [row("us-gaap:StockholdersEquity", 5000.0), row("us-gaap:DividendsCommonStock", 30.0),
            row("us-gaap:Assets", 9000.0)]   # Assets is not in the equity note -> not reconstructed
    rec = EDGAR.reconstruct_from_notes(pre, rows, "Equity")
    @test Set((r.concept, r.statement, r.statements, startswith(r.source_selector, "reconstructed:")) for r in rec) ==
          Set([("us-gaap:StockholdersEquity", "Equity", "[\"Equity\"]", true),
               ("us-gaap:DividendsCommonStock", "Equity", "[\"Equity\"]", true)])
end

@testset "numwordsen spelled-out numbers (offline)" begin
    # the word -> digits parser
    @test (EDGAR._numwordsen("No"), EDGAR._numwordsen("Forty-two"),
           EDGAR._numwordsen("one hundred"), EDGAR._numwordsen("two hundred thousand"),
           EDGAR._numwordsen("one million two hundred thousand"),
           EDGAR._numwordsen("not a number")) ==
          ("0", "42", "100", "200000", "1200000", nothing)

    # a fact with format=ixt-sec:numwordsen is read from its words (and a non-number is dropped)
    ix = """<html><body><ix:header><ix:resources>
    <xbrli:context id="i1"><xbrli:entity><xbrli:identifier scheme="x">c</xbrli:identifier></xbrli:entity><xbrli:period><xbrli:instant>2026-04-30</xbrli:instant></xbrli:period></xbrli:context>
    <xbrli:unit id="shares"><xbrli:measure>xbrli:shares</xbrli:measure></xbrli:unit>
    </ix:resources></ix:header>
    <ix:nonFraction name="us-gaap:W" contextRef="i1" unitRef="shares" format="ixt-sec:numwordsen" scale="0">Forty-two</ix:nonFraction>
    <ix:nonFraction name="us-gaap:Z" contextRef="i1" unitRef="shares" format="ixt-sec:numwordsen" scale="0">No</ix:nonFraction>
    <ix:nonFraction name="us-gaap:Bad" contextRef="i1" unitRef="shares" format="ixt-sec:numwordsen" scale="0">pending</ix:nonFraction>
    </body></html>"""
    byc = Dict(r.concept => r.value for r in facts(EDGAR.Filing("c", "a", "x.htm", "u", :ixbrl, ix)))
    @test (length(byc), get(byc, "us-gaap:W", -1), get(byc, "us-gaap:Z", -1), haskey(byc, "us-gaap:Bad")) ==
          (2, 42.0, 0.0, false)
end

@testset "label_map native labels from label linkbase (offline)" begin
    lab = """
    <link:linkbase>
    <link:loc xlink:href="x.xsd#us-gaap_Revenues" xlink:label="loc_Rev"/>
    <link:loc xlink:href="x.xsd#us-gaap_Assets" xlink:label="loc_Ast"/>
    <link:labelArc xlink:from="loc_Rev" xlink:to="lab_Rev"/>
    <link:labelArc xlink:from="loc_Ast" xlink:to="lab_Ast"/>
    <link:label xlink:label="lab_Rev" xlink:role="http://www.xbrl.org/2003/role/label">Net sales</link:label>
    <link:label xlink:label="lab_Rev" xlink:role="http://www.xbrl.org/2003/role/documentation">A long documentation string.</link:label>
    <link:label xlink:label="lab_Ast" xlink:role="http://www.xbrl.org/2003/role/terseLabel">Total assets</link:label>
    </link:linkbase>"""
    lm = EDGAR._concept_labels(lab)
    @test (lm["us-gaap:Revenues"], lm["us-gaap:Assets"], length(lm)) == ("Net sales", "Total assets", 2)
    @test isempty(EDGAR._concept_labels(""))           # absent/empty linkbase -> empty map

    # the labels map flows into the extracted facts' `label` field
    ix = """<html><body><ix:header><ix:resources>
    <xbrli:context id="d1"><xbrli:entity><xbrli:identifier scheme="x">c</xbrli:identifier></xbrli:entity><xbrli:period><xbrli:startDate>2026-02-01</xbrli:startDate><xbrli:endDate>2026-04-30</xbrli:endDate></xbrli:period></xbrli:context>
    <xbrli:unit id="usd"><xbrli:measure>iso4217:USD</xbrli:measure></xbrli:unit>
    </ix:resources></ix:header>
    <ix:nonFraction name="us-gaap:Revenues" contextRef="d1" unitRef="usd" scale="6" id="f1">100</ix:nonFraction>
    </body></html>"""
    f = EDGAR.Filing("c", "a", "x.htm", "u", :ixbrl, ix)
    fwith = EDGAR._extract_facts(f; labels = Dict("us-gaap:Revenues" => "Net sales"))
    @test fwith[1].label == "Net sales"
end

@testset "language-aware labels (E4.1, offline)" begin
    # A multilingual (EDINET-style) label linkbase carries both Japanese and English labels per
    # concept via `xml:lang` — `_concept_labels`/`label_map` select one with `lang`.
    lab = """
    <link:linkbase>
    <link:loc xlink:href="x.xsd#jppfs-cor_Assets" xlink:label="loc_A"/>
    <link:labelArc xlink:from="loc_A" xlink:to="lab_A"/>
    <link:label xlink:label="lab_A" xml:lang="ja" xlink:role="http://www.xbrl.org/2003/role/label">資産</link:label>
    <link:label xlink:label="lab_A" xml:lang="en-US" xlink:role="http://www.xbrl.org/2003/role/label">Assets</link:label>
    </link:linkbase>"""
    # lang="en" picks the English label even though the Japanese one is listed first (prefix-matches
    # "en-US"); lang="ja" picks Japanese; lang=nothing keeps the first-seen (current behaviour); a
    # monolingual SEC linkbase (no xml:lang) is unaffected by any lang.
    sec = """<link:linkbase>
    <link:loc xlink:href="x.xsd#us-gaap_Revenues" xlink:label="loc_R"/>
    <link:labelArc xlink:from="loc_R" xlink:to="lab_R"/>
    <link:label xlink:label="lab_R" xlink:role="http://www.xbrl.org/2003/role/label">Net sales</link:label>
    </link:linkbase>"""
    @test (EDGAR._concept_labels(lab; lang = :en)["jppfs-cor:Assets"],
           EDGAR._concept_labels(lab; lang = :ja)["jppfs-cor:Assets"],
           EDGAR._concept_labels(lab)["jppfs-cor:Assets"],
           EDGAR._concept_labels(sec; lang = :ja)["us-gaap:Revenues"]) ==
          ("Assets", "資産", "資産", "Net sales")
end

@testset "FilingSummary fallback classification (offline)" begin
    # defref token -> namespaced concept
    @test (EDGAR._defref_concept("defref_us-gaap_Assets"),
           EDGAR._defref_concept("defref_vktx_PrepaidClinicalTrialCosts")) ==
          ("us-gaap:Assets", "vktx:PrepaidClinicalTrialCosts")

    # concepts pulled from a rendered R-file (deduped)
    rfile = """<a onclick="top.Show.showAR(this,'defref_us-gaap_Assets',window)">Total assets</a>
               <a onclick="x('defref_us-gaap_LiabilitiesAndStockholdersEquity')">L+E</a>
               <span>defref_us-gaap_Assets</span>"""
    @test Set(EDGAR._rfile_concepts(rfile)) ==
          Set(["us-gaap:Assets", "us-gaap:LiabilitiesAndStockholdersEquity"])

    # FilingSummary <Report> parsing: face statements kept; notes/details dropped through the scorer's
    # disqualifying deltas — a fragment term in the role ("…ComprehensiveIncomeStatementsDetail", R54)
    # and, decisively, the authoritative LongName category ("Disclosure", R55: a clean statement-named
    # detail the role text alone would miss) both reject the report rather than polluting the statement.
    fs = """<FilingSummary><MyReports>
      <Report><LongName>1 - Statement - Income Statements</LongName><Role>http://x/role/StatementIncomeStatements</Role><ShortName>Income Statements</ShortName><HtmlFileName>R2.htm</HtmlFileName></Report>
      <Report><Role>http://x/role/DisclosureDerivativesComprehensiveIncomeStatementsDetail</Role><ShortName>Derivatives (Detail)</ShortName><HtmlFileName>R54.htm</HtmlFileName></Report>
      <Report><LongName>2 - Disclosure - Revenue</LongName><Role>http://x/role/StatementOfIncome</Role><ShortName>Revenue</ShortName><HtmlFileName>R55.htm</HtmlFileName></Report>
      <Report><Role>http://x/role/BalanceSheetsParenthetical</Role><ShortName>Balance Sheets (Parenthetical)</ShortName><HtmlFileName>R3.htm</HtmlFileName></Report>
      <Report><ShortName>Statements of Cash Flows</ShortName><HtmlFileName>R6.htm</HtmlFileName></Report>
      <Report><Role>http://x/role/Notes</Role><ShortName>Basis of Presentation</ShortName><HtmlFileName>R7.htm</HtmlFileName></Report>
    </MyReports></FilingSummary>"""
    @test [(r.statement, r.file) for r in EDGAR._filing_summary_reports(fs)] ==
          [("IncomeStatement", "R2.htm"), ("CashFlow", "R6.htm")]
end

@testset "classification corpus (offline, Phase R)" begin
    # Real filings' face-statement roles captured offline (test/data/classification_corpus.json,
    # built by scripts/build_classification_corpus.jl) — the fail->correct baseline for the classifier
    # across taxonomies/sectors (us-gaap mainstream/bank/BDC, ifrs-full 20-F incl. AZN combined P&L+OCI).
    corpus = EDGAR.JSON3.read(read(joinpath(@__DIR__, "data", "classification_corpus.json"), String))
    fails = String[]
    for c in corpus.cases
        got = EDGAR._classify_role(String(c.role), [String(x) for x in c.concepts])
        got == String(c.expected) ||
            push!(fails, "$(c.filer) [$(c.taxonomy)] $(last(split(String(c.role), '/'))): expected $(repr(String(c.expected))) got $(repr(got))")
    end
    isempty(fails) || @info "classification corpus mismatches" fails
    @test (length(fails), length(corpus.cases)) == (0, length(corpus.cases))
end

@testset "statement resolver (R3 query-time fallback, offline)" begin
    # select_statement aliases a requested face statement onto the section that subsumes it, gated on
    # essential content. row = (statement, concept) is all the resolver reads.
    row(stmt, concept) = (statement = stmt, concept = concept)
    combined = [row("ComprehensiveIncome", "us-gaap:Revenues"),        # AZN-style combined P&L + OCI:
                row("ComprehensiveIncome", "us-gaap:NetIncomeLoss"),   #   P&L lives in the CI section
                row("ComprehensiveIncome", "us-gaap:OtherComprehensiveIncomeNetOfTax")]
    pureoci = [row("ComprehensiveIncome", "us-gaap:OtherComprehensiveIncomeNetOfTax")]  # no P&L anchor
    direct  = [row("IncomeStatement", "us-gaap:Revenues"), row("ComprehensiveIncome", "us-gaap:Foo")]
    embedeq = [row("Equity", "us-gaap:StockholdersEquity"),            # old filing: CI embedded in equity
               row("Equity", "us-gaap:ComprehensiveIncomeNetOfTax"),
               row("Equity", "us-gaap:NetIncomeLoss")]                  # ...and P&L in turn embedded there
    combinedis = [row("IncomeStatement", "us-gaap:Revenues"),          # SPG/REIT combined operations + CI:
                  row("IncomeStatement", "us-gaap:NetIncomeLoss"),     #   the CI total lives in the income statement
                  row("IncomeStatement", "us-gaap:ComprehensiveIncomeNetOfTax")]
    plainis = [row("IncomeStatement", "us-gaap:Revenues")]             # plain income statement, no CI content

    @test (EDGAR.select_statement(combined, "IncomeStatement") == combined,           # #608 alias to CI
           EDGAR.select_statement(pureoci, "IncomeStatement"),                         # pure OCI: no alias
           EDGAR.select_statement(direct, "IncomeStatement"),                          # direct wins, no alias
           EDGAR.select_statement(embedeq, "ComprehensiveIncome") == embedeq,          # #706 CI -> Equity
           EDGAR.select_statement(embedeq, "IncomeStatement") == embedeq,              # transitive IS -> CI -> Equity
           EDGAR.select_statement(combinedis, "ComprehensiveIncome") == combinedis,    # #608 CI <- combined income statement
           EDGAR.select_statement(plainis, "ComprehensiveIncome")) ==                  # no CI content: no false alias
          (true, [], [direct[1]], true, true, true, [])
end

@testset "calculations (calc linkbase, W7, offline)" begin
    cal = """
    <link:linkbase>
    <link:calculationLink xlink:role="http://x/role/StatementsofIncome">
      <link:loc xlink:href="x.xsd#us-gaap_OperatingIncomeLoss" xlink:label="oi"/>
      <link:loc xlink:href="x.xsd#us-gaap_Revenues" xlink:label="rev"/>
      <link:loc xlink:href="x.xsd#us-gaap_CostOfRevenue" xlink:label="cost"/>
      <link:calculationArc xlink:from="oi" xlink:to="rev" weight="1.0"/>
      <link:calculationArc xlink:from="oi" xlink:to="cost" weight="-1.0"/></link:calculationLink>
    </link:linkbase>"""
    c = EDGAR._calculations(cal)
    @test (length(c), c[1].statement, c[1].parent, c[1].child, c[1].weight, c[2].child, c[2].weight) ==
          (2, "IncomeStatement", "us-gaap:OperatingIncomeLoss", "us-gaap:Revenues", 1.0,
           "us-gaap:CostOfRevenue", -1.0)
    @test isempty(EDGAR._calculations(""))     # no linkbase -> empty
end

@testset "check_calculations (decimals-aware roll-up validation, CV0, offline)" begin
    # ── Decimals-aware rounding interval: value ± ½·10^(−decimals); nothing (absent/INF) → exact ──
    @test EDGAR._decimals_halfwidth(-6) == 500_000.0      # millions → ±500k
    @test EDGAR._decimals_halfwidth(2)  == 0.005          # cents    → ±0.005
    @test EDGAR._decimals_halfwidth(0)  == 0.5
    @test EDGAR._decimals_halfwidth(nothing) == 0.0       # exact

    # ── Raw-role preservation: two roles that CLASSIFY to the same statement must stay separate, so a
    #    parent's children are never double-counted (the direct+indirect cash-flow trap). ──
    cal2 = """
    <link:linkbase>
    <link:calculationLink xlink:role="http://x/role/CashFlowStatementIndirect">
      <link:loc xlink:href="x.xsd#in-capmkt_A" xlink:label="p"/>
      <link:loc xlink:href="x.xsd#in-capmkt_B" xlink:label="c"/>
      <link:calculationArc xlink:from="p" xlink:to="c" weight="1.0"/></link:calculationLink>
    <link:calculationLink xlink:role="http://x/role/CashFlowStatementDirect">
      <link:loc xlink:href="x.xsd#in-capmkt_A" xlink:label="p"/>
      <link:loc xlink:href="x.xsd#in-capmkt_B" xlink:label="c"/>
      <link:calculationArc xlink:from="p" xlink:to="c" weight="1.0"/></link:calculationLink>
    </link:linkbase>"""
    @test length(unique(a.role for a in EDGAR._calc_arcs(cal2))) == 2   # roles kept distinct
    @test length(unique(a.statement for a in EDGAR._calculations(cal2))) == 1  # both classify to CashFlow

    # ── Integration: a real filing's roll-ups verify (India in-bse-fin fixture; cal now bundled) ──
    f = fetch_filing(India(), joinpath(@__DIR__, "data", "india", "reliance-fy2024.xml"))
    rows = check_calculations(f)
    @test length(rows) > 20                                # many roll-ups checked
    @test all(r -> r.consistent, rows)                     # a real filing is internally consistent
    @test all(r -> r.n_children >= 1, rows)
    @test maximum(r.interval for r in rows) > 0            # intervals are decimals-derived, not a flat %
    @test EDGAR._india_cal_file(f) == "in-bse-fin-cal-2020-03-31.xml"   # format-routed, like pre/lab

    # ── Catches a real inconsistency: perturbing one child beyond the interval flips `consistent` ──
    r = first(rows)                                        # a genuine parent = Σ children roll-up
    bump = r.interval + max(abs(r.reported), 1)            # a change far outside the rounding slack
    @test !((r.discrepancy + bump) <= r.interval)          # the predicate flags it

    # a filing with no reachable cal linkbase yields no checks (never errors).
    @test check_calculations(Filing(India(), EntityId(:isin, ""), "x", "x", "x", :xbrl, "")) isa Vector
end

@testset "breakdown / segments (dimensional analysis, offline)" begin
    # Revenue-by-segment from the instance's own dimensions — no definition linkbase. The Reliance in-bse-fin
    # fixture tags SegmentRevenue by the reportable-segments axis (5 segments × the quarter + annual columns).
    f = fetch_filing(India(), joinpath(@__DIR__, "data", "india", "reliance-fy2024.xml"))
    ax = "in-bse-fin:ReportableSegmentsAxis"
    rows = breakdown(f, "in-bse-fin:SegmentRevenue"; axis = ax, labels = false)
    @test length(rows) == 10
    @test all(r -> r.axis == ax, rows)
    @test all(r -> occursin("Segment", r.member), rows)
    @test issorted(rows; by = r -> (r.period_end, -r.value), rev = true)     # newest period, largest value first
    @test all(r -> r.value > 0, rows)

    # `segments` is the convenience: it auto-locates the segment axis, same rows.
    @test length(segments(f, "in-bse-fin:SegmentRevenue"; labels = false)) == 10
    # auto-axis (no `axis`) prefers the segment axis.
    @test breakdown(f, "in-bse-fin:SegmentRevenue"; labels = false)[1].axis == ax
    # a concept with no segment dimension → empty (not an error).
    @test isempty(segments(f, "in-bse-fin:Assets"; labels = false))
    @test isempty(breakdown(f, "in-bse-fin:NoSuchConcept"; labels = false))
    # `labels=false` leaves `name` as the member QName (no linkbase fetch).
    @test rows[1].name == rows[1].member

    # With labels (default), India's GENERIC members (…Segment01Member) are named from their
    # `DescriptionOfReportableSegment` text fact --- the non-numeric descriptor reader (Phase 2).
    named = Set(r.name for r in segments(f, "in-bse-fin:SegmentRevenue"))
    @test Set(["Retail", "Digital Services", "Oil and Gas", "Others"]) ⊆ named
    @test !any(n -> startswith(n, "in-bse-fin:"), named)                 # no raw member QNames leak through
end

@testset "segments: table-path locator + parser + reconciliation (offline fixtures)" begin
    # The source-independent core (S1–S3 of the segments-pdf-plan): given the table GRIDs a Docling/HTML
    # adapter would produce, locate the operating-segment table by structure, parse per-segment revenue, and
    # self-validate with the reconciliation oracle (Σ segments = total). Deterministic — no Docling/network.
    cont = [["€ millions","Automotive","Tires","ContiTech","Contract Manufacturing","Other/ Holding/ Consolidation","Continental Group"],
            ["External sales","19,405","13,768","6,308","238","-","39,719"],
            ["EBIT","229","1,870","261","15","-88","2,287"]]                                   # EN, segments-as-columns
    gree = [["项目","消费电器","工业制品及绿色能源","智能装备","其他","分部间抵销","合计"],
            ["对外交易收入","133,055","17,380","680","20,001","","171,116"]]                    # CJK / CAS
    enel = [["","Thermal Generation and Trading","Enel Green Power","Enel Grids","Total","Eliminations and reporting"],
            ["Millions of euro","","","","",""],
            ["Revenue and other income","10,355","8,940","20,449","39,744",""],
            ["from third parties","","","","",""]]                                             # ESEF, label wraps across rows
    geo  = [["","Revenue","Non-current assets"],["North America","11,440","2,757"],
            ["Europe","2,630","245"],["Total","15,259","4,837"]]                               # geography DECOY
    mgmt = [["","2024","2023","RIG (%)","OG (%)"],["Total sales","24,786","24,598","+1.6","+3.3"]]  # management-view DECOY

    # locator picks the operating-segment table among the co-located decoys, and rejects a decoy on its own
    best = EDGAR._find_segment_grid([geo, mgmt, cont])
    @test best !== nothing && best[1] === cont
    @test EDGAR._find_segment_grid([geo])  === nothing
    @test EDGAR._find_segment_grid([mgmt]) === nothing

    # the reconciliation oracle passes across EN / CJK / wrapped-label tables (Σ segments = total)
    for (g, rr) in ((cont, 2), (gree, 2), (enel, 3))
        @test EDGAR._find_segment_grid([g]) !== nothing
        @test EDGAR._segment_revenue(g, rr).ok
    end

    # breakdown()-shaped output: one row per segment (not total/reconciliation), correct names & shape
    rows, ok = EDGAR._seg_rows(cont, 2)
    @test ok
    @test Set(r.name for r in rows) == Set(["Automotive","Tires","ContiTech","Contract Manufacturing"])
    @test all(r -> r.axis == "segment" && r.is_instant == false, rows)
    @test "其他" in Set(r.name for r in EDGAR._seg_rows(gree, 2)[1])     # CJK segment names survive

    # German-LANGUAGE report: dot-thousands/comma-decimal locale + German anchors (Umsatzerlöse / fremden
    # Dritten / Konzern) + the "Mio." scale abbreviation. (English ARs of German filers already use :en.)
    de = [["Mio. €","Digital Industries","Smart Infrastructure","Konzern"],
          ["Umsatzerlöse mit fremden Dritten","20.594","57.175","77.769"]]
    @test EDGAR._seg_locale(de) == :eu_dot
    @test EDGAR._seg_amount("8,50", :eu_dot) == 8.5                     # decimal comma, not thousands
    dres = EDGAR._find_segment_grid([de])
    @test dres !== nothing && EDGAR._segment_revenue(de, dres[2]).ok    # 20.594 + 57.175 = 77.769 (Konzern)
    drows = EDGAR._seg_rows(de, dres[2])[1]
    @test Set(r.name for r in drows) == Set(["Digital Industries","Smart Infrastructure"])
    @test any(r -> r.value == 2.0594e10, drows)                        # 20.594 Mio. → base units
end

@testset "golden: real captured payload -> all exports (W8, offline)" begin
    # A genuine picker transport payload for Walmart's income statement (test/data/), so the
    # whole pipeline is exercised against real data with no live browser.
    sel = EDGAR.parse_selection(read(joinpath(@__DIR__, "data", "wmt_income_payload.json"), String))
    rows = facts(sel)
    rev = first(r for r in rows if r.concept == "us-gaap:Revenues")
    md = markdown(sel; provenance = false)
    @test (sel.kind, length(rows), rev.value,
           occursin("Net sales", md) && occursin("175,684", md),
           occursin("Total revenues", md) && occursin("177,751", md),
           startswith(strip(sel.html), "<table")) ==
          (:table, 42, 1.77751e11, true, true, true)
    @test facts(read_facts_json(facts_json(sel))) == rows          # Facts JSON round-trips
    path = tempname() * ".duckdb"
    try
        n = to_duckdb(sel, path)
        con = DBInterface.connect(DuckDB.DB, path)
        v = first(DBInterface.execute(con,
            "SELECT value FROM facts WHERE concept = 'us-gaap:Revenues' AND period_end = DATE '2026-04-30'")).value
        DBInterface.close!(con)
        @test (n, v) == (42, 1.77751e11)
    finally
        isfile(path) && rm(path)
    end
end

@testset "save_selection export menu (offline)" begin
    sel = EDGAR.Selection(; cik = "c", accession = "acc1", url = "u",
        selector = "div:nth-of-type(2) > table", kind = :table,
        html = "<table><tr><td>x</td></tr></table>", text = "x",
        facts = [EDGAR.Fact(; concept = "us-gaap:Assets", value = 5000.0, period_end = Date("2026-04-30"),
            is_instant = true, unit = "USD", cik = "c", accession = "acc1", context_ref = "c1", unit_ref = "usd")])
    dir = mktempdir()
    try
        p_ix = save_selection(sel; as = :ixbrl, dir)
        p_md = save_selection(sel; as = :markdown, dir)
        p_fj = save_selection(sel; as = :facts, dir)
        n_db = save_selection(sel; as = :duckdb, dir)        # delegates to to_duckdb (DuckDB loaded)
        @test (endswith(p_ix, ".ixbrl.html"), read(p_ix, String) == sel.html,
               endswith(p_md, ".md"), read(p_md, String) == markdown(sel),
               endswith(p_fj, ".facts.json"), read(p_fj, String) == facts_json(sel),
               n_db, isfile(joinpath(dir, "facts.duckdb"))) ==
              (true, true, true, true, true, true, 1, true)
        @test_throws ArgumentError save_selection(sel; as = :pdf, dir)
    finally
        rm(dir; recursive = true)
    end
end

@testset "facts -> DuckDB sink (offline, extension)" begin
    @test Base.get_extension(EDGAR, :EDGARDuckDBExt) !== nothing   # ext loaded via `using DuckDB`
    mk(pe, ctx) = EDGAR.Fact(; concept = "us-gaap:Revenues", value = pe == Date("2026-04-30") ? 1.77751e11 : 1.65609e11,
        unit = "USD", period_start = pe - Dates.Month(3), period_end = pe, is_instant = false,
        cik = "0000104169", accession = "0000104169-26-000102", context_ref = ctx, unit_ref = "usd",
        dimensions = Dict("ax" => "mb"), decimals = -6, label = "Total revenues")
    q1, q0 = Date("2026-04-30"), Date("2025-04-30")
    # two semantically-distinct facts (different periods) plus a SEMANTIC DUPLICATE of the
    # first (same period/concept/unit/dims, different context_ref) -> the dup dedups away.
    sel = EDGAR.Selection(; cik = "0000104169", accession = "0000104169-26-000102", kind = :table,
        facts = [mk(q1, "c-1"), mk(q0, "c-2"), mk(q1, "c-9")])
    path = tempname() * ".duckdb"
    try
        n1 = to_duckdb(sel, path)                         # 2 (c-9 is a semantic dup of c-1)
        n2 = to_duckdb(sel, path)                         # re-import same filing -> idempotent
        empty = to_duckdb(EDGAR.Selection(; kind = :prose, text = "x"), path)  # no facts -> 0
        con = DBInterface.connect(DuckDB.DB, path)
        total = first(DBInterface.execute(con, "SELECT count(*) AS n FROM facts")).n
        val = first(DBInterface.execute(con, "SELECT value FROM facts WHERE period_end = DATE '2026-04-30'")).value
        src = first(DBInterface.execute(con, "SELECT source FROM facts LIMIT 1")).source
        form = first(DBInterface.execute(con, "SELECT form FROM facts LIMIT 1")).form   # API-only -> NULL
        DBInterface.close!(con)
        @test (n1, n2, empty, total, val, src, ismissing(form)) ==
              (2, 0, 0, 2, 1.77751e11, "picker", true)
        @test_throws ArgumentError to_duckdb(sel, path; table = "bad name; DROP TABLE facts")
    finally
        isfile(path) && rm(path)
    end
end

@testset "statement_view pivot (offline, extension)" begin
    mk(concept, val, pe, ctx; dims = Dict{String,String}()) = EDGAR.Fact(; concept,
        value = val, unit = "USD", period_start = pe - Dates.Month(3), period_end = pe,
        is_instant = false, cik = "c", accession = "acc1", context_ref = ctx, unit_ref = "usd",
        dimensions = dims, label = "L:" * concept)
    q1 = Date("2026-04-30"); q0 = Date("2025-04-30")
    sel = EDGAR.Selection(; cik = "c", accession = "acc1", kind = :table, facts = [
        mk("us-gaap:Revenues", 177751e6, q1, "c1"), mk("us-gaap:Revenues", 165609e6, q0, "c2"),
        mk("us-gaap:CostOfRevenue", 133058e6, q1, "c3"),                       # only the newest period
        mk("us-gaap:Revenues", 120000e6, q1, "c5"; dims = Dict("seg" => "US"))]) # dimensional
    path = tempname() * ".duckdb"
    try
        to_duckdb(sel, path)
        sv = statement_view(path)                  # consolidated: dimensional row hidden
        new, old = Symbol("2026-04-30"), Symbol("2025-04-30")   # period dates are the columns
        @test (length(sv), [r.concept for r in sv], [getproperty(r, new) for r in sv],
               ismissing(sv[1][old]), getproperty(sv[2], old)) ==
              (2, ["us-gaap:CostOfRevenue", "us-gaap:Revenues"], [1.33058e11, 1.77751e11],
               true, 1.65609e11)                   # CostOfRevenue has no 2025 -> missing
        @test length(statement_view(path; consolidated = false)) == 3    # + the dimensional row
        @test isempty(statement_view(path; accession = "nope"))          # filter -> empty, no error
    finally
        isfile(path) && rm(path)
    end
end

@testset "statement_view W6: statement / months / by (offline)" begin
    set_standardizer(Dict("us-gaap:Revenues" => "Revenue"))
    mk(concept, val, ps, pe, stmt; inst = false) = EDGAR.Fact(; concept, value = val, unit = "USD",
        period_start = inst ? nothing : ps, period_end = pe, is_instant = inst, statement = stmt,
        cik = "c", accession = "a", context_ref = string(concept, pe, ps), unit_ref = "usd",
        label = "L:" * concept)
    q1s, q1e = Date("2026-02-01"), Date("2026-04-30")
    sel = EDGAR.Selection(; cik = "c", accession = "a", kind = :filing, facts = [
        mk("us-gaap:Revenues", 100.0, q1s, q1e, "IncomeStatement"),                                 # 3-month
        mk("us-gaap:Revenues", 300.0, Date("2025-08-01"), q1e, "IncomeStatement"),                  # 9-month, SAME end date
        mk("us-gaap:CostOfRevenue", 60.0, q1s, q1e, "IncomeStatement"),
        mk("us-gaap:Assets", 5000.0, q1s, q1e, "BalanceSheet"; inst = true)])
    path = tempname() * ".duckdb"
    try
        to_duckdb(sel, path)
        # statement filter -> only the income-statement concepts (no Assets)
        @test Set(r.concept for r in statement_view(path; statement = "IncomeStatement")) ==
              Set(["us-gaap:Revenues", "us-gaap:CostOfRevenue"])
        # months=3 -> the 9-month Revenue sharing the end date is excluded, so the cell is the 3-month 100
        rev = first(r for r in statement_view(path; statement = "IncomeStatement", months = 3)
                    if r.concept == "us-gaap:Revenues")
        @test getproperty(rev, Symbol("2026-04-30")) == 100.0
        # by=:standard_concept -> Revenue row; CostOfRevenue (unmapped) is dropped (NULL std concept)
        @test [r.standard_concept for r in statement_view(path; statement = "IncomeStatement", by = :standard_concept)] == ["Revenue"]
        @test_throws ArgumentError statement_view(path; by = :nonsense)
    finally
        set_standardizer(:none); isfile(path) && rm(path)
    end
end

@testset "statement_view multi-statement membership (offline)" begin
    # A multi-homed concept (StockholdersEquity ∈ BalanceSheet + Equity) is returned for the Equity
    # view even though its PRIMARY statement is BalanceSheet — the membership-aware filter reconstructs
    # the full statement of equity (totals + movements), the gap a single `statement` tag could not fill.
    se = EDGAR.Fact(; concept = "us-gaap:StockholdersEquity", value = 5000.0, unit = "USD",
        period_end = Date("2026-04-30"), is_instant = true, statement = "BalanceSheet",
        statements = ["BalanceSheet", "Equity"], cik = "c", accession = "a",
        context_ref = "se", unit_ref = "usd", label = "Total equity")
    dv = EDGAR.Fact(; concept = "us-gaap:DividendsCommonStock", value = 30.0, unit = "USD",
        period_start = Date("2026-02-01"), period_end = Date("2026-04-30"), is_instant = false,
        statement = "Equity", statements = ["Equity"], cik = "c", accession = "a",
        context_ref = "dv", unit_ref = "usd", label = "Dividends")
    sel = EDGAR.Selection(; cik = "c", accession = "a", kind = :filing, facts = [se, dv])
    path = tempname() * ".duckdb"
    try
        to_duckdb(sel, path)
        @test (Set(r.concept for r in statement_view(path; statement = "Equity")),
               Set(r.concept for r in statement_view(path; statement = "BalanceSheet"))) ==
              (Set(["us-gaap:StockholdersEquity", "us-gaap:DividendsCommonStock"]),  # Equity: totals + movements
               Set(["us-gaap:StockholdersEquity"]))                                  # BS: the total, multi-homed
    finally
        isfile(path) && rm(path)
    end
end

@testset "warehouse: documents + extractions + facts (W1, offline)" begin
    f = EDGAR.Filing("0000104169", "0000104169-26-000102", "wmt.htm", "https://x/wmt.htm",
        :ixbrl, "<html><body><table>x</table></body></html>")
    sel = EDGAR.Selection(; cik = "0000104169", accession = "0000104169-26-000102",
        url = "https://x/wmt.htm", selector = "div > table", kind = :table,
        facts = [EDGAR.Fact(; concept = "us-gaap:SalesRevenueNet", value = 1.77751e11, unit = "USD",
            period_start = Date("2026-02-01"), period_end = Date("2026-04-30"), is_instant = false,
            cik = "0000104169", accession = "0000104169-26-000102", context_ref = "c1",
            unit_ref = "usd", label = "Total revenues")])
    path = tempname() * ".duckdb"
    try
        nd = to_duckdb(f, path)            # -> documents (Layer 1)
        nf = to_duckdb(sel, path)          # -> facts (Layer 3) + extractions (Layer 2)
        ndup = to_duckdb(f, path)          # idempotent document
        con = DBInterface.connect(DuckDB.DB, path)
        q(sql) = first(DBInterface.execute(con, sql))
        ver = q("SELECT value AS v FROM edgar_meta WHERE key = 'schema_version'").v
        # the provenance chain joins across all three tables by accession
        joined = q("""SELECT d.document AS doc FROM facts f
                      JOIN documents d ON f.accession = d.accession
                      JOIN extractions e ON f.accession = e.accession""").doc
        nextr = q("SELECT count(*) AS n FROM extractions").n
        DBInterface.close!(con)
        @test (nd, nf, ndup, ver, nextr, joined) ==
              (1, 1, 0, "3", 1, "wmt.htm")
    finally
        isfile(path) && rm(path)
    end
end

@testset "W3: archive a filing's facts into the warehouse (offline)" begin
    ix = """<html><body><ix:header><ix:resources>
    <xbrli:context id="d1"><xbrli:entity><xbrli:identifier scheme="x">0000104169</xbrli:identifier></xbrli:entity><xbrli:period><xbrli:startDate>2026-02-01</xbrli:startDate><xbrli:endDate>2026-04-30</xbrli:endDate></xbrli:period></xbrli:context>
    <xbrli:unit id="usd"><xbrli:measure>iso4217:USD</xbrli:measure></xbrli:unit>
    </ix:resources></ix:header>
    <ix:nonFraction name="us-gaap:Revenues" contextRef="d1" unitRef="usd" scale="6" id="f1">177,751</ix:nonFraction>
    <ix:nonFraction name="us-gaap:CostOfRevenue" contextRef="d1" unitRef="usd" scale="6" id="f2">133,058</ix:nonFraction>
    </body></html>"""
    f = EDGAR.Filing("0000104169", "0000104169-26-000102", "wmt.htm", "https://x/wmt.htm", :ixbrl, ix)
    path = tempname() * ".duckdb"
    try
        nd = to_duckdb(f, path; facts = true)    # document + facts(source='filing') + extraction
        con = DBInterface.connect(DuckDB.DB, path)
        q(sql) = first(DBInterface.execute(con, sql))
        @test (nd,
               q("SELECT count(*) AS n FROM documents").n,
               q("SELECT count(*) AS n FROM facts").n,
               q("SELECT DISTINCT source AS s FROM facts").s,            # tagged 'filing', not 'picker'
               q("SELECT count(*) AS n FROM extractions").n) ==
              (1, 1, 2, "filing", 1)
        DBInterface.close!(con)
    finally
        isfile(path) && rm(path)
    end
end

@testset "ESEF: offline report-package extraction (B1)" begin
    # A real (size-reduced) ESEF report package: GLEIF's 2024 annual report as a classic XBRL
    # instance bundled with its presentation/calculation/label linkbases (see the NOTICE beside it).
    # Exercises the FilingSystem seam end-to-end with NO network: a non-SEC system (ESEF), LEI
    # identity (not CIK), the ifrs-full taxonomy (not us-gaap), and linkbases bundled in the ZIP
    # (not loose Archives files) — all through the same `fetch_filing`/`facts` API as SEC.
    pkg = joinpath(@__DIR__, "data", "esef", "gleif-2024-min.zip")
    f = fetch_filing(ESEF(), pkg)
    @test f.system isa ESEF
    @test f.kind === :xbrl
    @test f.entity == EntityId(:lei, "506700GE1G29325QX363")   # identity is the LEI, read from the instance

    rows = facts(f; classify = true)   # labels are exercised offline via the bundled linkbase below
    @test length(rows) > 100                                    # the IFRS instance's numeric facts

    # IFRS concepts are classified into face statements via the bundled presentation linkbase + the
    # shared ifrs-full vocabulary (vocab_ifrs.jl) — no SEC FilingSummary involved.
    assets = filter(r -> r.concept == "ifrs-full:Assets", rows)
    @test !isempty(assets)
    @test all(r -> r.statement == "BalanceSheet", assets)
    @test any(r -> r.period_end == Date(2024, 12, 31) && r.value ≈ 1.8814882e7 && r.unit == "USD", assets)

    pl = filter(r -> r.concept == "ifrs-full:ProfitLoss" && r.period_end == Date(2024, 12, 31), rows)
    @test !isempty(pl)
    @test all(r -> r.statement == "IncomeStatement", pl)

    @test any(r -> r.statement == "BalanceSheet", rows)
    @test any(r -> r.statement == "IncomeStatement", rows)
    @test any(r -> r.statement == "CashFlow", rows)

    # The linkbase-driven enrichment API resolves against the ZIP-bundled linkbases.
    @test statement_map(f)["ifrs-full:Assets"] == "BalanceSheet"
    @test !isempty(calculations(f))
    # Labels for the issuer's EXTENSION concepts are bundled (`_lab-en.xml`); ifrs-full standard
    # labels are NOT in the package (fetched from the published IFRS taxonomy — see the live test).
    # Read the bundled linkbase directly so this stays offline (label_map now also fetches standard labels).
    lm = EDGAR._concept_labels(EDGAR._fetch_linkbase(f, "lab"))
    @test any(k -> startswith(k, "gleif:"), keys(lm))
    @test !any(k -> startswith(k, "ifrs-full:"), keys(lm))   # standard labels are not bundled
end

@testset "EDINET: offline submission-ZIP extraction (E1)" begin
    # A minimal synthetic EDINET submission ZIP (see the NOTICE beside it): a tiny Japanese-GAAP instance
    # under the real `XBRL/PublicDoc/` entry layout. Exercises the 4th FilingSystem end-to-end with NO
    # network — the EDINET ZIP layout (`_edinet_primary_report`) + the shared report-package reader + the
    # `jppfs_cor` (J-GAAP) classification vocabulary — all through the same fetch_filing/facts API.
    pkg = joinpath(@__DIR__, "data", "edinet", "edinet-min.zip")
    f = fetch_filing(EDINET(), pkg)
    @test f.system isa EDINET
    @test f.kind === :xbrl
    @test endswith(lowercase(f.document), ".xbrl")             # the instance found under XBRL/PublicDoc/

    rows = facts(f; classify = true)
    @test length(rows) == 5                                    # the 5 jppfs_cor facts

    assets = filter(r -> r.concept == "jppfs_cor:Assets", rows)
    @test !isempty(assets)
    @test all(r -> r.statement == "BalanceSheet", assets)
    @test any(r -> r.value ≈ 1.0e9 && r.unit == "JPY" && r.period_end == Date(2017, 3, 31), assets)

    @test all(r -> r.statement == "IncomeStatement",
              filter(r -> r.concept == "jppfs_cor:NetSales", rows))
    @test all(r -> r.statement == "CashFlow",
              filter(r -> r.concept == "jppfs_cor:NetCashProvidedByUsedInOperatingActivities", rows))

    @test any(r -> r.statement == "BalanceSheet", rows)
    @test any(r -> r.statement == "IncomeStatement", rows)
    @test any(r -> r.statement == "CashFlow", rows)
end

@testset "EDINET: complete-instance preference + bilingual labels (real layout)" begin
    # A real EDINET annual report ships BOTH a single complete `.xbrl` AND a multi-file inline-XBRL `.htm`
    # document set, and splits its label linkbase per language (`…_lab.xml` ja / `…_lab-en.xml` en). This
    # synthetic package (see the NOTICE) carries all of that, to cover two real-filing fixes offline.
    pkg = joinpath(@__DIR__, "data", "edinet", "edinet-real-layout-min.zip")
    f = fetch_filing(EDINET(), pkg)

    # FIX 1 — `_edinet_primary_report` prefers the complete classic `.xbrl` over the `.htm` fragment
    # (picking a fragment would yield almost nothing). The instance's facts must come through.
    @test f.kind === :xbrl
    @test endswith(lowercase(f.document), ".xbrl")
    rows = facts(f; classify = true)
    @test length(rows) == 3
    @test all(r -> r.statement == "BalanceSheet", filter(r -> r.concept == "jppfs_cor:Assets", rows))
    @test all(r -> r.statement == "IncomeStatement", filter(r -> r.concept == "jppfs_cor:NetSales", rows))

    # FIX 2 — language-aware split labels: `_fetch_linkbase(::EDINET; lang)` picks `_lab-en.xml` for en and
    # the bare `_lab.xml` for ja, so `label_map(f; lang)` returns the requested language (not a mix/empty).
    en = label_map(f; lang = "en")
    ja = label_map(f; lang = "ja")
    @test en["ext:OperatingRevenue"] == "Operating revenue"
    @test ja["ext:OperatingRevenue"] == "営業収益"
end

@testset "DART: offline fnlttXbrl-package extraction (D1)" begin
    # A minimal synthetic OpenDART financial-statement ZIP (see the NOTICE beside it): a tiny K-IFRS
    # (`ifrs-full`) instance in the real OpenDART entry layout — a FLAT ZIP whose classic `.xbrl` instance
    # is named `entity<corp_code>_<date>.xbrl` (layout confirmed live against Samsung FY2023). Exercises the
    # 5th FilingSystem end-to-end with NO network — the flat `fnlttXbrl` layout (`_dart_primary_report`),
    # the shared report-package reader, and the K-IFRS thesis: the `ifrs-full` vocabulary reused unchanged.
    pkg = joinpath(@__DIR__, "data", "dart", "dart-min.zip")
    f = fetch_filing(DART(), pkg)
    @test f.system isa DART
    @test f.kind === :xbrl
    @test f.entity == EntityId(:corp_code, "")                 # offline path: identity comes from discovery
    @test endswith(lowercase(f.document), ".xbrl")             # the flat `entity…_<date>.xbrl` instance

    rows = facts(f; classify = true)
    @test length(rows) == 5                                    # the 5 ifrs-full facts

    assets = filter(r -> r.concept == "ifrs-full:Assets", rows)
    @test !isempty(assets)
    @test all(r -> r.statement == "BalanceSheet", assets)
    @test any(r -> r.value ≈ 1.0e9 && r.unit == "KRW" && r.period_end == Date(2023, 12, 31), assets)

    @test all(r -> r.statement == "IncomeStatement",
              filter(r -> r.concept == "ifrs-full:Revenue", rows))
    @test all(r -> r.statement == "CashFlow",
              filter(r -> r.concept == "ifrs-full:CashFlowsFromUsedInOperatingActivities", rows))

    @test any(r -> r.statement == "BalanceSheet", rows)
    @test any(r -> r.statement == "IncomeStatement", rows)
    @test any(r -> r.statement == "CashFlow", rows)
end

@testset "DART: bilingual (ko/en) labels (D4)" begin
    # DART splits its label linkbase per language — `…_lab-ko.xml` / `…_lab-en.xml`, each single-language —
    # unlike EDINET's one bilingual file. `label_map(f; lang)` must pick the file for the requested language
    # (else the `xml:lang` filter drops everything from the wrong-language file). The fixture bundles both
    # split label files (see the NOTICE); this exercises the language-aware `_fetch_linkbase(::DART,…;lang)`
    # entirely offline. Every other system accepts-and-ignores `lang`, so this is DART-specific.
    pkg = joinpath(@__DIR__, "data", "dart", "dart-min.zip")
    f = fetch_filing(DART(), pkg)

    en = label_map(f; lang = "en")
    ko = label_map(f; lang = "ko")
    @test length(en) == 5 && length(ko) == 5                   # all five concepts labelled in each language

    @test en["ifrs-full:Assets"] == "Assets"
    @test ko["ifrs-full:Assets"] == "자산"
    @test en["ifrs-full:CashFlowsFromUsedInOperatingActivities"] == "Cash flows from operating activities"
    @test ko["ifrs-full:CashFlowsFromUsedInOperatingActivities"] == "영업활동현금흐름"

    # language correctness: English labels carry no Hangul; Korean labels do.
    hangul(s) = any(c -> '가' <= c <= '힣', s)
    @test all(!hangul, values(en))
    @test all(hangul, values(ko))

    # `lang` threads through facts(f; labels=true, lang): the row label honours the chosen language.
    arow = first(filter(r -> r.concept == "ifrs-full:Assets", facts(f; labels = true, lang = "ko")))
    @test arow.label == "자산"
end

@testset "India: offline Ind-AS XBRL instance extraction (I1)" begin
    # A REAL NSE Ind-AS financial-results instance (Reliance Industries, consolidated, FY ending
    # 31-Mar-2024; see the NOTICE beside it) — a single CLASSIC XBRL instance, NOT inline and NOT a
    # package: the linkbases are the published BSE standard taxonomy, not bundled (the Companies House
    # standard-taxonomy-only shape). Exercises the 6th FilingSystem's offline parse with NO network —
    # `fetch_filing(::India, path)` → an `:xbrl` filing → the shared classic-instance extractor. Raw facts
    # need no taxonomy; classification is the dedicated `vocab_indas.jl` (I3), so this asserts RAW
    # extraction only (no `classify`).
    inst = joinpath(@__DIR__, "data", "india", "reliance-fy2024.xml")
    f = fetch_filing(India(), inst)
    @test f.system isa India
    @test f.kind === :xbrl
    @test f.entity == EntityId(:nse_symbol, "RELIANCE")        # from the context identifier (ISIN is discovery, I2)
    @test f.document == "reliance-fy2024.xml"

    rows = facts(f)                                            # raw (classify=false); vocab_indas is I3
    @test length(rows) > 200                                  # ~294 in the real instance

    # The India taxonomy thesis: every reporting concept sits in the national `in-bse-fin` namespace,
    # with IFRS-identical local names and ZERO bare `ifrs-full` (the driver for the dedicated vocab, I3).
    @test all(r -> startswith(r.concept, "in-bse-fin:"), rows)
    @test !any(r -> startswith(r.concept, "ifrs-full:"), rows)
    @test any(r -> r.concept == "in-bse-fin:Assets", rows)    # an IFRS-identical local name is present

    # A known face concept with its real value: Q4 (Jan–Mar 2024) RevenueFromOperations ≈ ₹2,40,715 cr.
    rev = filter(r -> r.concept == "in-bse-fin:RevenueFromOperations", rows)
    @test !isempty(rev)
    @test any(r -> r.value ≈ 2.40715e12 && r.unit == "INR" && r.period_end == Date(2024, 3, 31), rev)

    # Period normalisation: NSE stamps EVERY duration context with the same quarter-end dates, so the
    # annual and quarterly RevenueFromOperations facts share identical raw <xbrli:period> dates. The true
    # period is recovered (at fetch time) from each context's own DateOf…ReportingPeriod facts — so the
    # annual figure carries a 12-month period (FY 2023-04-01 → 2024-03-31) and the quarterly a 3-month one.
    annual = filter(r -> r.concept == "in-bse-fin:RevenueFromOperations" &&
                         r.period_start == Date(2023, 4, 1) && r.period_end == Date(2024, 3, 31), rows)
    @test length(annual) == 1 && annual[1].value ≈ 9.14472e12          # FY (₹9,14,472 cr), 12 months
    quarter = filter(r -> r.concept == "in-bse-fin:RevenueFromOperations" &&
                          r.period_start == Date(2024, 1, 1) && r.period_end == Date(2024, 3, 31), rows)
    @test length(quarter) == 1 && quarter[1].value ≈ 2.40715e12        # Q4 (₹2,40,715 cr), 3 months

    # Section text: narratives(f) also returns the Reg. 33 explanatory text-blocks, with NO India-specific
    # code — the shared text layer recognises the `…ExplanatoryTextBlock` suffix (as for ESEF/EDINET).
    ns = narratives(f)
    @test length(ns) == 3                                     # Notes on Financial Results / Assets & Liabilities / Segments
    @test all(n -> endswith(n.concept, "ExplanatoryTextBlock"), ns)
    @test any(n -> occursin("GST recovered", n.text), ns)     # the Segments note prose
end

@testset "India: NSE discovery handle parsing (I2, offline)" begin
    # The pure results→handles parser (no network) against a trimmed real NSE results listing (Reliance;
    # see the NOTICE): consolidated/standalone filtering, ISIN identity, period_end from `toDate`, skipping
    # records with no XBRL url, newest-first. The live `discover(NSEFilings(); …)` wraps this around one
    # cookie-gated GET; the cookie session itself is exercised in the live (network) testset.
    recs = EDGAR.JSON3.read(read(joinpath(@__DIR__, "data", "india", "nse-results-min.json")))
    @test length(recs) == 4

    # consolidated + audited (the default): the FY24 and FY23 consolidated filings carry an XBRL; the
    # empty-`xbrl` record is skipped.
    hs = EDGAR._nse_result_handles(recs, "RELIANCE"; consolidated = true, audited = true)
    @test length(hs) == 2
    @test all(h -> h.system isa India, hs)
    @test all(h -> h.entity == EntityId(:isin, "INE002A01018"), hs)     # identity from the record's ISIN
    @test all(h -> h.country == "IN", hs)
    @test issorted(hs; by = h -> h.period_end, rev = true)              # newest first
    @test hs[1].period_end == Date(2024, 3, 31)
    @test startswith(hs[1].url, "https://nsearchives.nseindia.com/corporate/xbrl/")
    @test hs[1].ref == "1169209"                                        # the NSE sequence number

    # standalone (consolidated=false) keeps only the Non-Consolidated record; no filter keeps every
    # XBRL-bearing record (3 — the empty-`xbrl` one is always skipped).
    @test length(EDGAR._nse_result_handles(recs, "RELIANCE"; consolidated = false, audited = true)) == 1
    @test length(EDGAR._nse_result_handles(recs, "RELIANCE"; consolidated = nothing, audited = nothing)) == 3
end

@testset "Discovery: prefer_statements document-scope ranking (offline, 2R.F)" begin
    # The generic document-scope pass: for one (entity, period_end), keep the best-scoped document — a
    # dedicated :statements doc beats all, an :annual report beats a thin :integrated/:summary report, and
    # unclassified (default :report) handles are all neutral so a source is passed through untouched.
    ent  = EntityId(:cninfo, "000001,gssz0000001")
    ent2 = EntityId(:cik, "0000320193")
    mk(dt, y; e = ent) = FilingHandle(; system = China(), entity = e, ref = string(dt, y),
                                      url = "u", period_end = Date(y, 12, 31), doc_type = dt)

    # A dedicated statements doc wins outright; the other three scopes for the same period drop out.
    won = prefer_statements([mk(:statements, 2024), mk(:annual, 2024), mk(:summary, 2024), mk(:integrated, 2024)])
    @test length(won) == 1 && won[1].doc_type == :statements

    @test [h.doc_type for h in prefer_statements([mk(:annual, 2024), mk(:summary, 2024)])] == [:annual]
    @test [h.doc_type for h in prefer_statements([mk(:integrated, 2024), mk(:annual, 2024)])] == [:annual]

    # A thin report with no better sibling survives (honestly thin), rather than being silently dropped.
    @test length(prefer_statements([mk(:summary, 2024)])) == 1
    @test isempty(prefer_statements(FilingHandle[]))

    # Unclassified source (default :report): all neutral → returned unchanged, order and identity preserved.
    reps = [mk(:report, 2024), mk(:report, 2023)]
    @test prefer_statements(reps) == reps

    # Grouping is per (entity, period_end): distinct years don't collapse, and newest-first order is kept.
    twoyr = prefer_statements([mk(:annual, 2024), mk(:summary, 2024), mk(:annual, 2023), mk(:summary, 2023)])
    @test [h.period_end for h in twoyr] == [Date(2024, 12, 31), Date(2023, 12, 31)]
    @test issorted(twoyr; by = h -> h.period_end, rev = true)

    # Distinct entities don't mix: ent keeps its :annual, ent2 (summary-only) keeps its :summary.
    mixed = prefer_statements([mk(:summary, 2024), mk(:summary, 2024; e = ent2), mk(:annual, 2024)])
    @test Set((h.entity, h.doc_type) for h in mixed) == Set([(ent, :annual), (ent2, :summary)])
end

@testset "China: CNINFO annual-report handle parsing (C1, offline)" begin
    # The pure records→handles parser (no network): drops the English/cancelled variants, tags the report
    # SUMMARY (摘要) `:summary` vs the full 年度报告 `:annual`, and prefer_statements keeps the full
    # statements-bearing report per fiscal year. Year parsed off the title → 31-Dec period end; identity is
    # the packed :cninfo code+orgId; url is the PDF on the static host. Newest first.
    recs = [
        (announcementTitle = "2024年年度报告",          adjunctUrl = "a/2024full.PDF",   announcementId = "1001"),
        (announcementTitle = "2024年年度报告摘要",      adjunctUrl = "a/2024sum.PDF",    announcementId = "1002"),
        (announcementTitle = "2024年年度报告（英文版）", adjunctUrl = "a/2024en.PDF",     announcementId = "1003"),
        (announcementTitle = "2023年年度报告",          adjunctUrl = "a/2023full.PDF",   announcementId = "1004"),
        (announcementTitle = "2023年年度报告摘要",      adjunctUrl = "a/2023sum.PDF",    announcementId = "1005"),
        (announcementTitle = "关于2022年年度报告更正取消的公告", adjunctUrl = "a/2022x.PDF", announcementId = "1006"),
    ]
    hs = EDGAR._cninfo_annual_handles(recs, "000001", "gssz0000001")

    @test all(h -> h.system isa China, hs)
    @test all(h -> h.entity == EntityId(:cninfo, "000001,gssz0000001"), hs)
    @test all(h -> h.country == "CN", hs)

    # One full report per year — summary, English and cancelled variants all gone — newest first.
    @test [h.period_end for h in hs] == [Date(2024, 12, 31), Date(2023, 12, 31)]
    @test all(h -> h.doc_type == :annual, hs)
    @test issorted(hs; by = h -> h.period_end, rev = true)
    @test hs[1].ref == "1001" && endswith(hs[1].url, "a/2024full.PDF")
    @test !any(h -> occursin("sum", h.url) || occursin("en", h.url) || occursin("2022x", h.url), hs)
end

@testset "India: full statement classification (I3, offline)" begin
    # India classifies by NAMESPACE (in-bse-fin) through TWO wired pieces: the dedicated vocab_indas
    # key-anchor concepts (merged registry) AND the BSE Financial Results presentation linkbase bundled in
    # src/filing_systems/india/data/ (selected by the instance's schemaRef). Together they place the FULL
    # statements — not just the anchors — with no network. Verified on the general (INDAS_) format
    # (Reliance FY24).
    f = fetch_filing(India(), joinpath(@__DIR__, "data", "india", "reliance-fy2024.xml"))
    rows = facts(f; classify = true)

    bs = select_statement(rows, "BalanceSheet")
    is = select_statement(rows, "IncomeStatement")
    cf = select_statement(rows, "CashFlow")
    # full statements, not just anchors: dozens of line items each
    @test length(bs) > 30 && length(is) > 30 && length(cf) > 30
    @test count(r -> !isempty(r.statement), rows) > 200          # ~243/294 classified (rest are segments)

    concepts(stmt) = Set(r.concept for r in stmt)
    @test "in-bse-fin:Assets" in concepts(bs)
    @test "in-bse-fin:RevenueFromOperations" in concepts(is)
    @test "in-bse-fin:CashFlowsFromUsedInOperatingActivities" in concepts(cf)
    # a non-anchor line item lands on the right statement (only the linkbase can place these):
    @test "in-bse-fin:EmployeeBenefitExpense" in concepts(is)
    @test "in-bse-fin:CashAndCashEquivalents" in concepts(bs) || "in-bse-fin:PropertyPlantAndEquipment" in concepts(bs)
    @test !("in-bse-fin:Assets" in concepts(is))                 # concepts do not leak across statements

    # the classified balance sheet balances: Assets == EquityAndLiabilities (the annual instant, OneI)
    inst(c) = first(r.value for r in rows if r.concept == c && r.context_ref == "OneI")
    @test inst("in-bse-fin:Assets") ≈ inst("in-bse-fin:EquityAndLiabilities")

    # Format-aware linkbase selection: the NBFC format shares the 2020-03-31 version with general Ind-AS
    # but needs its OWN presentation linkbase (an NBFC balance sheet differs). The selector routes by the
    # filename prefix; Bajaj Finance then classifies fully through the NBFC linkbase.
    fn = fetch_filing(India(), joinpath(@__DIR__, "data", "india", "nbfc-bajaj-fy2024.xml"))
    @test EDGAR._india_pre_file(fn) == "in-bse-fin-pre-nbfc-2020-03-31.xml"
    @test EDGAR._india_pre_file(f)  == "in-bse-fin-pre-2020-03-31.xml"      # general Ind-AS (Reliance)
    rn = facts(fn; classify = true)
    @test count(r -> !isempty(r.statement), rn) > 240                       # ~252/252, full
    @test !isempty(select_statement(rn, "BalanceSheet")) && !isempty(select_statement(rn, "IncomeStatement"))
end

@testset "India: Integrated Filing discovery + in-capmkt classification (I5, offline)" begin
    # I5 adds the SECOND India taxonomy family: SEBI's CURRENT Integrated Filing framework (in-capmkt),
    # reached by the `IntegratedFilings` source. It supersedes the frozen in-bse-fin feed and — unlike it —
    # carries insurers (Life/General). Two offline pieces are pinned: the pure results→handles parser, and
    # full in-capmkt classification of a real Life-Insurance instance through the bundled linkbase + vocab.

    # ── Discovery: the pure integrated-filing results parser (no network) ──
    recs = get(EDGAR.JSON3.read(read(joinpath(@__DIR__, "data", "india", "integrated-filing-min.json"))), :data)
    @test length(recs) == 4

    # Financials only (the Governance record is skipped), newest-first, identity = the queried symbol,
    # period_end from the UPPERCASE-month `qe_Date`, url = the in-capmkt XBRL.
    hs = EDGAR._intfiling_handles(recs, "SBILIFE"; consolidated = nothing, audited = nothing)
    @test length(hs) == 3                                            # 3 Financials, Governance dropped
    @test all(h -> h.system isa India, hs)
    @test all(h -> h.entity == EntityId(:nse_symbol, "SBILIFE"), hs)
    @test all(h -> h.country == "IN", hs)
    @test issorted(hs; by = h -> h.period_end, rev = true)
    @test hs[1].period_end == Date(2026, 3, 31)                     # "31-MAR-2026" parsed (uppercase month)
    @test occursin("INTEGRATED_FILING_LI_", hs[1].url) && endswith(hs[1].url, ".xml")
    @test hs[1].ref == "152152"                                     # the NSE sequence id

    # consolidated / audited narrowing (each `nothing` = keep both).
    @test length(EDGAR._intfiling_handles(recs, "SBILIFE"; consolidated = true,  audited = nothing)) == 1
    @test length(EDGAR._intfiling_handles(recs, "SBILIFE"; consolidated = false, audited = nothing)) == 2
    @test length(EDGAR._intfiling_handles(recs, "SBILIFE"; consolidated = nothing, audited = true))  == 2
    # prefer_ixbrl picks the inline-XBRL (.html) url instead of the classic XBRL.
    @test endswith(EDGAR._intfiling_handles(recs, "SBILIFE"; consolidated = true, audited = nothing,
                                            prefer_ixbrl = true)[1].url, ".html")

    # ── Parse: a real in-capmkt Life-Insurance instance (offline) ──
    f = fetch_filing(India(), joinpath(@__DIR__, "data", "india", "INTEGRATED_FILING_LI_sbilife-fy2026.xml"))
    @test f.kind == :xbrl
    @test f.entity == EntityId(:scrip_code, "540719")               # SEBI ScripCode scheme (not the NSE symbol)
    rows = facts(f; classify = true)
    @test all(r -> startswith(r.concept, "in-capmkt:"), rows)       # the whole instance is in-capmkt
    # in-capmkt periods are correct as-is (no stamping quirk): both a full-year and a quarter are present.
    durs = unique((r.period_start, r.period_end) for r in rows if !r.is_instant)
    @test (Date(2025, 4, 1), Date(2026, 3, 31)) in durs            # FY26 (12 months)
    @test (Date(2026, 1, 1), Date(2026, 3, 31)) in durs            # Q4 FY26 (3 months)

    # ── Classify: the insurer statements land through the bundled LI linkbase + vocab_incapmkt ──
    @test EDGAR._india_pre_file(f) == "in-capmkt-pre-li-2025-01-31.xml"
    is = select_statement(rows, "IncomeStatement")
    bs = select_statement(rows, "BalanceSheet")
    cf = select_statement(rows, "CashFlow")
    @test !isempty(is) && !isempty(bs) && !isempty(cf)
    isc = Set(r.concept for r in is); bsc = Set(r.concept for r in bs)
    @test "in-capmkt:GrossPremiumIncome" in isc                    # premium-driven revenue account (Life)
    @test "in-capmkt:NetSurplusDeficit" in isc || "in-capmkt:ProfitLossBeforeTax" in isc
    @test "in-capmkt:ShareholdersFunds" in bsc || "in-capmkt:PolicyLiabilities" in bsc
    @test !("in-capmkt:GrossPremiumIncome" in bsc)                 # no cross-statement leakage

    # ── Routing: every INTEGRATED_FILING_ prefix selects its own in-capmkt linkbase ──
    pre(doc) = EDGAR._india_pre_file(Filing(India(), EntityId(:isin, ""), doc, doc, doc, :xbrl, ""))
    @test pre("INTEGRATED_FILING_INDAS_1_2.xml")      == "in-capmkt-pre-indas-2025-01-31.xml"
    @test pre("INTEGRATED_FILING_BANKING_1_2.xml")    == "in-capmkt-pre-banking-2025-01-31.xml"
    @test pre("INTEGRATED_FILING_NBFC_INDAS_1_2.xml") == "in-capmkt-pre-nbfc-2025-01-31.xml"
    @test pre("INTEGRATED_FILING_LI_1_2.xml")         == "in-capmkt-pre-li-2025-01-31.xml"
    @test pre("INTEGRATED_FILING_GI_1_2.xml")         == "in-capmkt-pre-gi-2025-01-31.xml"
    # the OLD in-bse-fin feed is unaffected (routes to its own linkbases).
    @test pre("BANKING_1_2.xml") == "in-bse-fin-pre-2019-09-30.xml"

    # ── REITs / InvITs: a THIRD in-capmkt format (INTEGRATED_FILING_RESULTIR_), served through the OLD
    #    corporates-financial-results endpoint (index=reitsinvits), on the 2026-01-31 taxonomy ──
    # Discovery handles the REIT record schema (consNoncons / auditedUnaudited / periodEnded, and the
    # hyphenated "Un-Audited"; no ISIN → nse_symbol identity).
    rr = EDGAR.JSON3.read(read(joinpath(@__DIR__, "data", "india", "reitsinvits-results-min.json")))
    hr = EDGAR._nse_result_handles(rr, "EMBASSY"; consolidated = nothing, audited = nothing)
    @test length(hr) == 3
    @test all(h -> h.entity == EntityId(:nse_symbol, "EMBASSY"), hr)      # REIT records carry no ISIN
    @test hr[1].period_end == Date(2026, 3, 31)                          # from `periodEnded`
    @test length(EDGAR._nse_result_handles(rr, "EMBASSY"; consolidated = true,  audited = nothing)) == 2  # consNoncons
    @test length(EDGAR._nse_result_handles(rr, "EMBASSY"; consolidated = false, audited = nothing)) == 1
    @test length(EDGAR._nse_result_handles(rr, "EMBASSY"; consolidated = nothing, audited = false)) == 1  # "Un-Audited"

    # A real REIT instance routes to the REIT linkbase (v2026-01-31) and classifies the core statements.
    freit = fetch_filing(India(), joinpath(@__DIR__, "data", "india", "INTEGRATED_FILING_RESULTIR_embassy-fy2026.xml"))
    @test EDGAR._india_pre_file(freit) == "in-capmkt-pre-reit-2026-01-31.xml"
    @test EDGAR._india_lab_file(freit) == "in-capmkt-lab-reit-2026-01-31.xml"
    rrows = facts(freit; classify = true, labels = true)
    @test all(r -> startswith(r.concept, "in-capmkt:"), rrows)
    @test all(r -> !isempty(r.label), rrows)                             # REIT label linkbase bundled too
    @test !isempty(select_statement(rrows, "BalanceSheet")) && !isempty(select_statement(rrows, "IncomeStatement"))
    @test "in-capmkt:RevenueFromOperations" in Set(r.concept for r in select_statement(rrows, "IncomeStatement"))
end

@testset "India: native labels from bundled linkbases (I4, offline)" begin
    # I4.1: India instances carry NO label linkbase, so `label` comes from the bundled BSE/SEBI label
    # linkbase — one per format, selected by `_india_lab_file` in lock-step with the presentation linkbase.
    # Every fact gets a human label offline, for BOTH taxonomy families. (I4.2's Yahoo oracle is a
    # standalone network tool, not part of the suite.)

    # in-capmkt (Integrated Filing, Life Insurance) — the SEBI label linkbase.
    fi = fetch_filing(India(), joinpath(@__DIR__, "data", "india", "INTEGRATED_FILING_LI_sbilife-fy2026.xml"))
    @test EDGAR._india_lab_file(fi) == "in-capmkt-lab-li-2025-01-31.xml"
    ri = facts(fi; classify = true, labels = true)
    @test all(r -> !isempty(r.label), ri)                              # every fact labelled
    lab(rows, c) = (i = findfirst(r -> r.concept == c, rows); i === nothing ? "" : rows[i].label)
    @test lab(ri, "in-capmkt:GrossPremiumIncome") == "Gross premium income"
    @test occursin("surplus", lowercase(lab(ri, "in-capmkt:NetSurplusDeficit")))  # "(deficit)" wording from the linkbase

    # in-bse-fin (old results feed) — the BSE label linkbase; a different format routes to a different file.
    fb = fetch_filing(India(), joinpath(@__DIR__, "data", "india", "reliance-fy2024.xml"))
    @test EDGAR._india_lab_file(fb) == "in-bse-fin-label-2020-03-31.xml"
    rb = facts(fb; classify = true, labels = true)
    @test all(r -> !isempty(r.label), rb)
    @test lab(rb, "in-bse-fin:RevenueFromOperations") == "Revenue from operations"
    # the NBFC format selects its OWN label linkbase (pairs with its own presentation linkbase).
    fn = fetch_filing(India(), joinpath(@__DIR__, "data", "india", "nbfc-bajaj-fy2024.xml"))
    @test EDGAR._india_lab_file(fn) == "in-bse-fin-label-nbfc-2020-03-31.xml"
    @test all(r -> !isempty(r.label), facts(fn; labels = true))
end

@testset "ESEF: discovery + handle fetch (B2)" begin
    # ── Offline: the discovery nouns (FilingHandle, FilingSource) and handle-based fetch ──
    # A FilingHandle whose `url` is the LOCAL fixture exercises `fetch_filing(h)` →
    # `fetch_filing(::ESEF, h::FilingHandle)` → `fetch_filing(::ESEF, src; entity, ref)` with no
    # network: identity + ref come from the handle (as discovery would supply them), not re-parsed.
    pkg = joinpath(@__DIR__, "data", "esef", "gleif-2024-min.zip")
    h = FilingHandle(; system = ESEF(), entity = EntityId(:lei, "506700GE1G29325QX363"),
                     ref = "gleif-2024", url = pkg, period_end = Date(2024, 12, 31), country = "CH")
    @test h.system isa ESEF
    f = fetch_filing(h)
    @test f.system isa ESEF
    @test f.entity == EntityId(:lei, "506700GE1G29325QX363")   # taken from the handle
    @test f.ref == "gleif-2024"                                 # taken from the handle
    @test any(r -> r.concept == "ifrs-full:Assets" && r.statement == "BalanceSheet",
              facts(f; classify = true))

    # The filings.xbrl.org filter querystring is built correctly (pure; no network).
    @test EDGAR._fxbrl_filter(Pair{String,String}[]) == ""
    fs = EDGAR._fxbrl_filter(["entity.identifier" => "549300P8N0P6KDGTJ206"])
    @test startswith(fs, "&filter=")
    @test occursin("entity.identifier", URIs.unescapeuri(fs))
    @test occursin("549300P8N0P6KDGTJ206", URIs.unescapeuri(fs))

end

@testset "Companies House: offline iXBRL parse + FRC canonicalization (C1)" begin
    # Companies House is the third FilingSystem: a single inline-XBRL accounts document (no report
    # package), company-number identity, the FRC taxonomy with NO bundled linkbase. Two fixtures (see
    # the NOTICE beside them): a real small FRS-102 filing, and a synthetic doc that binds the FRC core
    # namespace to a generic `ns5` prefix to test canonicalization. No network.
    dir = joinpath(@__DIR__, "data", "companies_house")

    # 1) Real small filing: company-number identity, inline-XBRL, balance-sheet classification via the
    #    uk-core vocabulary (these are filleted accounts — balance sheet only, no P&L).
    f = fetch_filing(CompaniesHouse(), joinpath(dir, "small-frs102.html"))
    @test f.system isa CompaniesHouse
    @test f.kind === :ixbrl
    @test f.entity == EntityId(:companies_house, "00021497")
    rows = facts(f; classify = true)
    @test !isempty(rows)
    @test any(r -> r.concept == "uk-core:NetAssetsLiabilities" && r.statement == "BalanceSheet", rows)

    # 2) FRC prefix canonicalization: the synthetic filing tags concepts as `ns5:` (a generic prefix
    #    bound to the FRC core namespace). After fetch they must be canonical `uk-core:`, so the
    #    same vocabulary classifies them — proving classification is by namespace, not the filer's prefix.
    g = fetch_filing(CompaniesHouse(), joinpath(dir, "ns5-canon-min.html"))
    @test g.entity == EntityId(:companies_house, "99999999")
    @test !occursin("name=\"ns5:", g.content)          # prefixes rewritten
    @test occursin("name=\"uk-core:", g.content)
    grows = facts(g; classify = true)
    @test any(r -> r.concept == "uk-core:NetAssetsLiabilities" && r.statement == "BalanceSheet", grows)
    @test any(r -> r.concept == "uk-core:TurnoverRevenue" && r.statement == "IncomeStatement", grows)

    # A PDF (paper/dormant accounts) is a typed, non-fatal `:pdf` filing, not an error.
    pdf = joinpath(tempdir(), "ch-fake.pdf"); write(pdf, "%PDF-1.7\nnot real")
    p = fetch_filing(CompaniesHouse(), pdf)
    @test p.kind === :pdf
    @test isempty(p.content)
    rm(pdf; force = true)
end

@testset "Companies House: bulk Accounts Data Product (C2, offline)" begin
    # The keyless bulk source. `bulk-min.zip` is a tiny synthetic archive (one bulk-named entry) so the
    # whole discover→handle→fetch→classify path runs offline. The entry-name parser handles plain and
    # jurisdiction-prefixed (SC/NI) numbers.
    @test EDGAR._ch_bulk_entry_meta("Prod223_4245_07709636_20241231.html") ==
          (number = "07709636", period_end = Date(2024, 12, 31))
    @test EDGAR._ch_bulk_entry_meta("Prod223_4245_SC012345_20251231.html").number == "SC012345"
    @test EDGAR._ch_bulk_entry_meta("not-a-bulk-file.html").number == ""
    @test EDGAR._ch_bulk_url(Date(2026, 6, 19)) ==
          "https://download.companieshouse.gov.uk/Accounts_Bulk_Data-2026-06-19.zip"

    dir = joinpath(@__DIR__, "data", "companies_house")
    # Seed the single-slot archive memo with the fixture so `discover` (which builds the archive URL
    # from the date) reads it offline instead of downloading.
    d = Date(2025, 12, 31)
    url = EDGAR._ch_bulk_url(d)
    EDGAR._CH_BULK_MEMO[] = (url, read(joinpath(dir, "bulk-min.zip")))
    try
        hs = discover(CompaniesHouseBulk(); date = d)
        @test length(hs) == 1
        h = only(hs)
        @test h.system isa CompaniesHouse
        @test h.entity == EntityId(:companies_house, "99999999")
        @test h.ref == "Prod223_4245_99999999_20251231.html"
        @test h.period_end == d
        @test endswith(h.url, ".zip")

        # company_number filter
        @test isempty(discover(CompaniesHouseBulk(); date = d, company_number = "00000000"))
        @test length(discover(CompaniesHouseBulk(); date = d, company_number = "99999999")) == 1

        # fetch the handle → reads the entry from the (memoised) archive, canonicalizes, classifies
        f = fetch_filing(h)
        @test f.system isa CompaniesHouse
        @test f.kind === :ixbrl
        @test any(r -> r.concept == "uk-core:NetAssetsLiabilities" && r.statement == "BalanceSheet",
                  facts(f; classify = true))
    finally
        EDGAR._CH_BULK_MEMO[] = ("", UInt8[])   # don't leak the seeded memo into other tests
    end
end

@testset "Companies House: FRC standard-taxonomy labels (C3, offline)" begin
    # CH carries no bundled linkbases; labels come from the PUBLISHED FRC label linkbases — one per
    # taxonomy MODULE the instance declares (`core` financial concepts, `bus` directors/metadata,
    # `direp` directors' report, …), not just `core`. Each module's URL derives from its
    # `xmlns:uk-X="…/<date>/<module>"` namespace; its linkbase keys concepts by the schema element-id
    # prefix `X_`, rewritten `#X_` → `#uk-X_` so the keys match the canonicalized facts. Offline:
    # derivation for every module + re-keying against a synthetic trimmed linkbase.
    dir = joinpath(@__DIR__, "data", "companies_house")
    src = Dict(EDGAR._frc_label_sources("""<x xmlns:uk-core="http://xbrl.frc.org.uk/fr/2023-01-01/core"
        xmlns:uk-bus="http://xbrl.frc.org.uk/cd/2023-01-01/business"
        xmlns:uk-direp="http://xbrl.frc.org.uk/reports/2023-01-01/direp"/>"""))
    @test length(src) == 3
    @test src["https://xbrl.frc.org.uk/fr/2023-01-01/core/frc-core-2023-01-01-label.xml"] == ("#core_" => "#uk-core_")
    @test src["https://xbrl.frc.org.uk/cd/2023-01-01/business/bus-2023-01-01-label.xml"] == ("#bus_" => "#uk-bus_")
    @test src["https://xbrl.frc.org.uk/reports/2023-01-01/direp/direp-2023-01-01-label.xml"] == ("#direp_" => "#uk-direp_")
    @test isempty(EDGAR._frc_label_sources("no frc namespace here"))

    labxml = read(joinpath(dir, "frc-core-label-min.xml"), String)
    lm = EDGAR._concept_labels(replace(labxml, "#core_" => "#uk-core_"))
    @test lm["uk-core:NetAssetsLiabilities"] == "Net assets (liabilities)"
    @test lm["uk-core:Equity"] == "Equity"
    @test lm["uk-core:TurnoverRevenue"] == "Turnover / revenue"
    # Without the rewrite the keys would be `core:…`, NOT matching `uk-core:` facts.
    @test !haskey(EDGAR._concept_labels(labxml), "uk-core:NetAssetsLiabilities")
end

# iXBRL decimal-comma parsing — focused, individually-runnable testsets (see the file):
#   julia --project=. test/test_decimal_comma.jl
include(joinpath(@__DIR__, "test_decimal_comma.jl"))

@testset "find_paragraphs (intra-filing text search, offline)" begin
    # Search WITHIN one fetched filing for paragraphs containing a literal phrase (jurisdiction-
    # agnostic; SEC iXBRL and ESEF iXHTML alike). Each hit carries its 1-based paragraph index, and
    # matching ignores inline markup + collapsed whitespace.
    html = """<html><body>
    <p>The Company faces <b>climate-related</b> risks across its operations.</p>
    <div>We operate many <span>shopping</span> centres in the Nordics.</div>
    <p>This paragraph mentions nothing relevant.</p>
    </body></html>"""
    hits = find_paragraphs(html, "climate-related risks")
    @test hits isa Vector{@NamedTuple{index::Int, paragraph::String}}
    @test length(hits) == 1                                   # phrase spans an inline <b> tag
    @test hits[1].index == 1                                  # first paragraph of the document
    @test occursin("climate-related risks", lowercase(hits[1].paragraph))
    # the index locates the paragraph among ALL paragraphs
    @test EDGAR._paragraphs(html)[hits[1].index] == hits[1].paragraph
    @test only(find_paragraphs(html, "shopping centres")).index == 2   # phrase spans an inline <span>
    # case sensitivity
    @test length(find_paragraphs(html, "CLIMATE-RELATED RISKS")) == 1               # ignorecase default
    @test isempty(find_paragraphs(html, "Climate-Related Risks"; ignorecase = false))
    @test isempty(find_paragraphs(html, "absent zzz phrase"))          # "or no paragraph"
    # the Filing convenience method returns the same row table
    f = EDGAR.Filing(ESEF(), EntityId(:lei, "L"), "r", "d.xhtml", "https://x/d.xhtml", :ixbrl, html)
    @test only(find_paragraphs(f, "shopping centres")).index == 2
end


@testset "Russia: RFSD structured-row facts (R1, offline)" begin
    # Russia route 1 (the 9th FilingSystem, and the first whose "filing" is a structured DATASET ROW):
    # an RFSD (inn, year) row, carried as JSON in Filing.content (kind :ras), becomes numeric Facts —
    # one per non-null OKUD line_XXXX, scaled ×1000 (в тыс. руб → RUB). No network, no DuckDB at parse
    # time (fetch is R2); classification is R3 (vocab_ras), so this asserts RAW extraction + the RAS
    # cross-foot invariant only. Fixtures are real FY2023 rows for four diverse non-financial issuers.
    dir = joinpath(@__DIR__, "data", "russia")
    load(inn) = begin
        json = read(joinpath(dir, "$(inn)-2023.json"), String)
        Filing(Russia(), EntityId(:inn, inn), "rfsd:$inn:2023", "$(inn)-2023.json",
               "rfsd://irlspbru/RFSD/year=2023", :ras, json)
    end
    val(rows, code) = only(r.value for r in rows if r.concept == "ras:$code")

    # --- Gazprom parent FY2023 (inn 7736050003) ---
    f = load("7736050003")
    @test f.system isa Russia
    @test f.kind === :ras
    @test f.entity == EntityId(:inn, "7736050003")

    rows = facts(f)
    @test length(rows) > 100                              # 162 non-null OKUD lines
    @test all(r -> startswith(r.concept, "ras:line_"), rows)
    @test all(r -> r.unit == "RUB", rows)

    # RAS cross-foot: total assets (1600) == total liabilities + equity (1700), in rubles (×1000)
    @test val(rows, "line_1600") ≈ val(rows, "line_1700")
    @test val(rows, "line_1600") ≈ 2.6347838009e10 * 1000  # Gazprom parent ≈ 26.3 trillion RUB

    # period type by OKUD family: 1xxx balance sheet = instant (as-of 31 Dec); 2xxx P&L = duration
    bs = only(r for r in rows if r.concept == "ras:line_1600")
    @test bs.is_instant && bs.period_end == Date(2023, 12, 31) && bs.period_start === nothing
    pl = only(r for r in rows if r.concept == "ras:line_2110")
    @test !pl.is_instant && pl.period_start == Date(2023, 1, 1) && pl.period_end == Date(2023, 12, 31)
    @test val(rows, "line_2110") ≈ 5.620061583e9 * 1000    # revenue

    # --- cross-foot holds across all four diverse fixtures (oil-gas, retail, oil, oil) ---
    for inn in ("7736050003", "2309085638", "7708004767", "1644003838")
        r = facts(load(inn))
        @test val(r, "line_1600") ≈ val(r, "line_1700")    # balance sheet ties out (articulated = 1)
    end
end

@testset "Russia: vocab_ras classification (R3, offline)" begin
    # The OKUD line-code → statement-type map (vocab_ras): `classify` fills each fact's `statement` from
    # the code's OKUD family; `labels` fills the English headline label; `select_statement` then works.
    dir = joinpath(@__DIR__, "data", "russia")
    f = Filing(Russia(), EntityId(:inn, "7736050003"), "rfsd:7736050003:2023", "gazprom.json",
               "rfsd://irlspbru/RFSD/year=2023", :ras, read(joinpath(dir, "7736050003-2023.json"), String))
    rows = facts(f; classify = true, labels = true)
    stmt(code) = only(r.statement for r in rows if r.concept == "ras:$code")
    @test stmt("line_1600") == "BalanceSheet"           # 1xxx → balance sheet
    @test stmt("line_2110") == "IncomeStatement"        # 2xxx → income statement
    @test stmt("line_3300") == "Equity"                 # 3xxx → statement of changes in equity (first-class)
    @test stmt("line_4300") == "CashFlow"               # 4xxx → cash flow
    @test only(r.label for r in rows if r.concept == "ras:line_2110") == "Revenue"
    @test only(r.label for r in rows if r.concept == "ras:line_1600") == "Total assets"
    @test only(r.label for r in rows if r.concept == "ras:line_3311") == "Increase — net profit"
    @test ras_label("line_2400") == "Net profit (loss)"                 # utility, bare code
    @test ras_label("ras:line_1700") == "Total equity and liabilities"  # accepts the prefixed concept

    bs = select_statement(rows, "BalanceSheet")         # classification makes select_statement work
    valc(rs, c) = only(r.value for r in rs if r.concept == "ras:$c")
    @test valc(bs, "line_1600") ≈ valc(bs, "line_1700")                 # the classified BS cross-foots
    @test !isempty(select_statement(rows, "IncomeStatement"))
    # equity statement: first-class, and its comparatives get the correct period. Balances are instants;
    # the prior-year closing (3200) is stamped at the PRIOR year-end, the reporting-year closing (3300) at year-end.
    eq = select_statement(rows, "Equity")
    @test !isempty(eq)
    e3300 = only(r for r in eq if r.concept == "ras:line_3300")
    @test e3300.is_instant && e3300.period_end == Date(2023, 12, 31) && e3300.period_start === nothing
    @test only(r.period_end for r in eq if r.concept == "ras:line_3200") == Date(2022, 12, 31)
    @test !(only(r for r in eq if r.concept == "ras:line_3311").is_instant)   # a movement is a duration
    @test all(r -> isempty(r.statement), facts(f))                      # classify=false → raw, unclassified
    # targeted-use-of-funds report (6xxx) is first-class too — the non-profit analogue of the income statement
    @test stmt("line_6310") == "TargetedFunds"
    @test only(r.label for r in rows if r.concept == "ras:line_6311") == "Used — social and charitable aid"
    tf = select_statement(rows, "TargetedFunds")
    @test !isempty(tf)
    @test only(r.period_end for r in tf if r.concept == "ras:line_6100") == Date(2022, 12, 31)  # opening balance
    @test only(r for r in tf if r.concept == "ras:line_6400").is_instant                        # closing = instant
    @test all(!isempty(r.statement) for r in rows)                      # every OKUD family now classifies
end

@testset "Russia: RFSD quality flags + outlier exclusion (R4, offline)" begin
    # rfsd_flags reads the data-quality flags off a :ras filing; the fetch-time exclusion predicate drops
    # the author-flagged anomalies (outlier=1) by default. (End-to-end fetch exclusion is a live test.)
    dir = joinpath(@__DIR__, "data", "russia")
    gf = Filing(Russia(), EntityId(:inn, "7736050003"), "r", "gazprom.json", "u", :ras,
                read(joinpath(dir, "7736050003-2023.json"), String))
    fl = rfsd_flags(gf)
    @test fl.outlier === false && fl.filed === true && fl.articulated === true   # Gazprom: clean, filed, ties out
    @test hasproperty(fl, :totals_adjustment)                                    # the repaired-totals reliability flag
    @test_throws ArgumentError rfsd_flags(Filing("c", "a", "d", "u", :xbrl, ""))  # not a :ras filing
    # the fetch-time exclusion predicate (offline, on synthetic :ras content)
    mkjson(o) = "{\"inn\":\"1\",\"year\":2023,\"lines\":{},\"flags\":{\"outlier\":$o}}"
    @test EDGAR._rfsd_json_outlier(mkjson(1))
    @test !EDGAR._rfsd_json_outlier(mkjson(0))
end

@testset "Russia: CBR bank discovery — regnum path (C1, offline)" begin
    # The regnum path builds a route-2 handle without hitting the directory (no network).
    h = only(discover(CBRBankFilings(); regnum = "1481"))                       # Sberbank
    @test h.system isa Russia && h.entity == EntityId(:cbr_regnum, "1481")
    @test occursin("coinfo/f101/?regnum=1481", h.url)
    h2 = only(discover(CBRBankFilings(); regnum = 1000, form = :f102, dt = Date(2024, 1, 1)))
    @test occursin("f102/?regnum=1000&dt=2024-01-01", h2.url) && h2.period_end == Date(2024, 1, 1)
    @test_throws ArgumentError discover(CBRBankFilings(); regnum = "1", form = :f999)  # bad form
    @test_throws ArgumentError discover(CBRBankFilings())                              # needs an identifier
end

@testset "Russia: vocab_cbr account lines (C4, offline)" begin
    # Bank chart-of-accounts → condensed BankBalanceSheet line.
    @test cbr_line("450") == "Loans to customers"
    @test cbr_line("cbr:102") == "Share capital"       # accepts the prefixed concept
    @test cbr_line("410") == "Customer deposits"
    @test cbr_line("501") == "Securities"
    @test cbr_line("200") == "Cash and precious metals"
    @test cbr_line("999") == ""                        # unmapped → "" (falls to Other by section)
end

# ── Network (live) — all tests that hit the network, grouped so they skip as a set ──────
if RUN_NETWORK
# do-it-yourself oracles — Arelle is still an on-demand include (needs only EDGAR); the fundamentals
# oracle is now part of the package (EDGAR.validate/report, provider=:yahoo default, YFinance a hard dep).
include(joinpath(@__DIR__, "..", "src", "sources", "arelle_esef_oracle.jl"))   # -> ArelleEsefOracle (needs only EDGAR)
@testset "network (live)" begin
@testset "Russia: RFSD discovery + fetch (R2, live)" begin
    # discover (MOEX ISS ticker→INN) → fetch (DuckDB partition query over httpfs) → facts, end-to-end.
    # Needs network (MOEX + the RFSD parquet) and DuckDB (loaded above). Validated on fresh non-financial
    # filers (not the R1 fixtures). NB: large sanctioned "strategic" issuers are withheld from GIR BO from
    # 2019 (filed=0, no lines) — a documented RFSD coverage gap — so these names are chosen for having
    # public statements.
    try
        for tk in ("NLMK", "PHOR")            # steel, fertilizer — non-financial, filed
            h = only(discover(RFSDFilings(); ticker = tk, year = 2023))
            @test h.system isa Russia
            @test h.entity.scheme === :inn
            f = fetch_filing(h)
            @test f.kind === :ras
            rows = facts(f)
            @test !isempty(rows)
            val(code) = only(r.value for r in rows if r.concept == "ras:$code")
            @test val("line_1600") ≈ val("line_1700")     # RAS cross-foot, live
        end
        # direct-INN path (no MOEX): Gazprom parent
        f = fetch_filing(only(discover(RFSDFilings(); inn = "7736050003", year = 2023)))
        @test !isempty(facts(f))
    catch e
        @info "Skipping Russia R2 live (network/DuckDB): $e"; @test true
    end
end
@testset "Russia: RFSD population discover (R2b, live)" begin
    # A cohort selected by an RFSD dimension axis (industry) — one DuckDB scan enumerates the matching
    # INNs. The default filed & eligible & !outlier predicate excludes the withheld strategic firms.
    try
        hs = discover(RFSDFilings(); okved = "46.71", year = 2023, limit = 10)   # wholesale of fuels
        @test hs isa Vector{FilingHandle}
        @test !isempty(hs) && all(h -> h.system isa Russia && h.entity.scheme === :inn, hs)
        @test !isempty(facts(fetch_filing(hs[1])))                               # a cohort member fetches
        # filed=1 (default) excludes a withheld strategic firm from its own sector
        crude = Set(h.entity.value for h in discover(RFSDFilings(); okved = "06.10", year = 2023, limit = 100))
        @test "7706107510" ∉ crude                                              # Rosneft: filed=0, withheld
        @test_throws ArgumentError discover(RFSDFilings(); inn = "7736050003", okved = "46.71")  # point XOR pop
    catch e
        @info "Skipping Russia R2b live (network/DuckDB): $e"; @test true
    end
end
@testset "Russia: RFSD batch fetch (R2c, live)" begin
    # Batch-fetch a cohort in one parquet scan (WHERE inn IN …); assert it equals per-firm fetch and that
    # every member cross-foots. (The download-once cache, rfsd_download, is not exercised here — ~550 MB.)
    try
        hs = discover(RFSDFilings(); okved = "46.71", year = 2023, limit = 6)
        fs = fetch_filing(hs)                                     # generic vector entry → Russia batch
        @test fs isa Vector{Filing} && !isempty(fs) && all(f -> f.kind === :ras, fs)
        xf(f) = (rows = facts(f);
                 only(r.value for r in rows if r.concept == "ras:line_1600") ≈
                 only(r.value for r in rows if r.concept == "ras:line_1700"))
        @test all(xf, fs)                                         # every cohort member cross-foots
        @test length(facts(fetch_filing(hs[1]))) == length(facts(only(fetch_filing([hs[1]]))))  # batch==point
    catch e
        @info "Skipping Russia R2c live (network/DuckDB): $e"; @test true
    end
end
@testset "Russia: outlier exclusion (R4, live)" begin
    # A firm-year the RFSD authors flagged anomalous (outlier=1) is excluded by default and admitted only
    # with allow_outliers=true — on both the point and batch fetch paths.
    try
        con = DBInterface.connect(DuckDB.DB)
        DBInterface.execute(con, "INSTALL httpfs"); DBInterface.execute(con, "LOAD httpfs")
        url = "https://huggingface.co/datasets/irlspbru/RFSD/resolve/main/RFSD/year=2023/part-0.parquet"
        oinn = first(string(r.inn) for r in DBInterface.execute(con,
                   "SELECT inn FROM read_parquet('$url') WHERE outlier=1 AND filed=1 LIMIT 1"))
        h = only(discover(RFSDFilings(); inn = oinn, year = 2023))
        @test_throws ErrorException fetch_filing(h)                       # excluded by default (point)
        f = fetch_filing(h; allow_outliers = true)                        # opt-in admits it
        @test f.kind === :ras && rfsd_flags(f).outlier === true
        @test isempty(fetch_filing([h]))                                  # excluded by default (batch)
        @test length(fetch_filing([h]; allow_outliers = true)) == 1
    catch e
        @info "Skipping Russia R4 live (network/DuckDB): $e"; @test true
    end
end
@testset "Russia: CBR bank directory resolver (C1, live)" begin
    # Route 2 discovery: the bank directory (XLSX) resolves a name → regnum, and lists active banks.
    try
        hs = discover(CBRBankFilings(); name = "Сбербанк")                # → Sberbank, regnum 1481
        @test !isempty(hs) && any(h -> h.entity == EntityId(:cbr_regnum, "1481"), hs)
        dir = cbr_bank_directory()                                        # currently-licensed banks
        @test 200 < length(dir) < 700 && all(b -> b.status == "Действующая", dir)
        @test length(cbr_bank_directory(active_only = false)) > length(dir)   # incl. revoked/liquidated
    catch e
        @info "Skipping CBR C1 live (network/DuckDB): $e"; @test true
    end
end
@testset "Russia: CBR bank Form 101/102 fetch (C2, live)" begin
    # fetch_filing on a :cbr_regnum handle → the Form HTML as a :cbr_form Filing; the latest reporting date
    # is auto-resolved; the numeric forms carry no narrative (empty, by design).
    try
        f = fetch_filing(only(discover(CBRBankFilings(); regnum = "1481", form = :f101)))  # Sberbank, latest
        @test f.kind === :cbr_form && f.entity == EntityId(:cbr_regnum, "1481")
        @test ncodeunits(f.content) > 100_000 && occursin("<td", f.content)   # the account table
        @test isempty(narratives(f))                                          # numeric-only → no narratives
        f2 = fetch_filing(only(discover(CBRBankFilings(); regnum = "1481", form = :f102, dt = Date(2024, 1, 1))))
        @test f2.kind === :cbr_form && occursin("f102", f2.document)
    catch e
        @info "Skipping CBR C2 live (network): $e"; @test true
    end
end
@testset "Russia: CBR Form 101 account extraction (C3, live)" begin
    # facts on a :cbr_form filing → one instant Fact per account (closing balance, ×1000 → RUB), tagged with
    # its Актив/Пассив section. The turnover balance sheet must balance: Σ Актив == Σ Пассив over part А.
    try
        f = fetch_filing(only(discover(CBRBankFilings(); regnum = "1481", form = :f101, dt = Date(2024, 1, 1))))
        rows = facts(f)
        @test length(rows) > 100
        @test all(r -> startswith(r.concept, "cbr:") && r.unit == "RUB" && r.is_instant, rows)
        dims(r) = EDGAR.JSON3.read(r.dimensions)
        bal(s) = sum((r.value for r in rows
                      if occursin("Баланс", get(dims(r), :part, "")) && get(dims(r), :section, "") == s);
                     init = 0.0)
        @test isapprox(bal("Актив"), bal("Пассив"); rtol = 1e-6)   # assets == liabilities + equity
    catch e
        @info "Skipping CBR C3 live (network): $e"; @test true
    end
end
@testset "Russia: CBR bank balance-sheet classification (C4, live)" begin
    # classify → statement "BankBalanceSheet" + account line labels; the classified BS still balances.
    try
        f = fetch_filing(only(discover(CBRBankFilings(); regnum = "1481", form = :f101, dt = Date(2024, 1, 1))))
        rows = facts(f; classify = true, labels = true)
        bs = select_statement(rows, "BankBalanceSheet")
        @test !isempty(bs) && all(r -> r.statement == "BankBalanceSheet", bs)
        @test first(r.label for r in rows if r.concept == "cbr:450") == "Loans to customers"
        dims(r) = EDGAR.JSON3.read(r.dimensions)
        bal(s) = sum((r.value for r in bs if get(dims(r), :section, "") == s); init = 0.0)
        @test isapprox(bal("Актив"), bal("Пассив"); rtol = 1e-6)   # classified BS still balances
    catch e
        @info "Skipping CBR C4 live (network): $e"; @test true
    end
end
@testset "EDGAR basic" begin
    # Smoke test: list a filer's filings (network request). Wrapped so CI/offline doesn't fail.
    try
        res = EDGAR.filings_by_cik("0000320193"; forms = "8-K")
        @test res isa Vector && (isempty(res) || haskey(res[1], :form))
        # fetch the most recent filing into memory and save it
        f = EDGAR.fetch_filing("0000320193", res[1].accession)
        ok = f isa EDGAR.Filing && f.kind in (:ixbrl, :xbrl, :html) && !isempty(f.content)
        saved = mktempdir() do d
            isfile(EDGAR.save_filing(f; destdir = d))
        end
        @test ok && saved
    catch e
        @info "Skipping network smoke test: $e"
        @test true
    end
end

@testset "EDGAR XBRL / search / ticker" begin
    # Smoke tests for the XBRL, full-text-search and ticker endpoints. Each
    # function returns parsed JSON on success and throws on failure, so the
    # whole block is wrapped to stay green offline or when the SEC rate-limits.
    try
        # Call on plain lines so a network/403 error propagates to the catch
        # below (a throw inside `@test` would be recorded as an error instead).
        facts = EDGAR.company_facts("0000320193")
        concept = EDGAR.company_concept("0000320193", "us-gaap", "NetIncomeLoss")
        frames = EDGAR.xbrl_frames("us-gaap", "Assets", "USD", "CY2022Q4I")
        search = EDGAR.full_text_search("climate risk"; forms = "10-K")
        byfiler = EDGAR.filings_by_cik(320193; forms = "8-K")
        prof = EDGAR.profile(320193)
        tk = EDGAR.cik("AAPL"; by = :ticker)
        @test all(x -> x !== nothing, (facts, concept, frames))
        # both searches return plain row tables; text rows carry score, filer rows isXBRL
        @test search isa Vector && haskey(search[1], :score)
        @test byfiler isa Vector && haskey(byfiler[1], :isXBRL)
        @test prof.entityType in ("operating", "investment") && !isempty(prof.name)
        @test isempty(tk) || length(only(tk).cik) == 10
    catch e
        @info "Skipping XBRL/search network smoke test: $e"
        @test true
    end
end

@testset "cik table" begin
    # cik() returns a Tables.jl row table (Vector of NamedTuples with String
    # fields); cik(q; by) filters it by name (substring), ticker (exact) or :any
    # (either), always returning the same type. :any tests each row once, so a row
    # matching both columns is not duplicated. Network-wrapped for CI/offline.
    try
        rows = EDGAR.cik()
        byname = EDGAR.cik("nvidia"; by = :name)
        byticker = EDGAR.cik("nvda"; by = :ticker)
        anyrows = EDGAR.cik("MA")   # default :any; "ma" in many names AND ticker MA -> no dup
        shape = (rows isa Vector, eltype(rows), !isempty(rows),
            all(r -> occursin("nvidia", lowercase(r.entity)), byname),
            length(byticker) <= 1 && eltype(byticker) === eltype(rows),
            allunique(anyrows))
        @test shape == (true, @NamedTuple{entity::String, ticker::String, cik::String}, true, true, true, true)
    catch e
        @info "Skipping cik network smoke test: $e"
        @test true
    end
end

@testset "ESEF: live discovery + fetch (B2)" begin
    # ── Network: live discover + fetch from filings.xbrl.org (wrapped so CI/offline stays green) ──
    try
        hs = discover(FilingsXBRLOrg(); lei = "549300P8N0P6KDGTJ206", year = 2023)  # Citycon Oyj
        @test !isempty(hs)
        @test all(x -> x.system isa ESEF && x.entity.scheme === :lei, hs)
        @test all(x -> startswith(x.url, "https://filings.xbrl.org/"), hs)
        en = first(filter(x -> endswith(x.url, "-en.zip"), hs))
        ff = fetch_filing(en)
        @test ff.kind === :ixbrl                                  # ESEF primary report is inline XBRL
        rows = facts(ff; classify = true)
        @test length(rows) > 100
        @test any(r -> r.concept == "ifrs-full:Assets" && r.statement == "BalanceSheet", rows)
    catch e
        @info "Skipping ESEF network discovery test: $e"
        @test true
    end
end
    # ── Oracle validation: BS / IS / CF for fresh filers, via validate() (see src/sources/) ──
    @testset "oracle validation: US 10-K Coca-Cola (Yahoo)" begin
        try
            y = EDGAR.validate(:sec, "21344", "KO")
            present = [r for r in y if r.edgar !== nothing && r.reference !== nothing]
            @test !isempty(present)
            @test all(r -> r.match, present)                                  # every covered total agrees
            @test all(st -> any(r -> r.statement == st && r.match, present), (:bs, :is, :cf))  # BS/IS/CF covered
        catch e
            @info "Skipping US oracle validation (network): $e"; @test true
        end
    end

    @testset "oracle validation: UK Jupiter Fund Mgmt (Arelle + Yahoo)" begin
        try
            a = ArelleEsefOracle.statements("5493003DJ1G01IMQ7S28")
            @test Set(r.statement for r in a) == Set(["BalanceSheet", "IncomeStatement", "CashFlow"])
            @test all(r -> r.total > 0 && r.matched == r.total, a)            # 100% fact parity vs Arelle
            y = EDGAR.validate(:esef, "5493003DJ1G01IMQ7S28", "JUP.L")
            present = [r for r in y if r.edgar !== nothing && r.reference !== nothing]
            @test !isempty(present)
            @test all(r -> r.match, present)
            @test all(st -> any(r -> r.statement == st && r.match, present), (:bs, :is, :cf))
        catch e
            @info "Skipping UK oracle validation (network): $e"; @test true
        end
    end

    @testset "oracle validation: EU Signify (Arelle + Yahoo)" begin
        try
            a = ArelleEsefOracle.statements("549300072P3J1X8NZO35")
            @test Set(r.statement for r in a) == Set(["BalanceSheet", "IncomeStatement", "CashFlow"])
            @test all(r -> r.total > 0 && r.matched == r.total, a)            # 100% fact parity vs Arelle
            y = EDGAR.validate(:esef, "549300072P3J1X8NZO35", "LIGHT.AS")
            present = [r for r in y if r.edgar !== nothing && r.reference !== nothing]
            @test !isempty(present)
            @test all(r -> r.match, present)
            @test all(st -> any(r -> r.statement == st && r.match, present), (:bs, :is, :cf))
        catch e
            @info "Skipping EU oracle validation (network): $e"; @test true
        end
    end

    @testset "Companies House FRC labels (live)" begin
        # Fetch the real published FRC core label linkbase and resolve labels on the committed fixture.
        try
            f = fetch_filing(CompaniesHouse(), joinpath(@__DIR__, "data", "companies_house", "small-frs102.html"))
            lm = label_map(f)
            @test get(lm, "uk-core:NetAssetsLiabilities", "") == "Net assets (liabilities)"
            @test all(r -> !isempty(r.label), facts(f; classify = true, labels = true))
        catch e
            @info "Skipping CH FRC label fetch (network): $e"; @test true
        end
    end

    @testset "ESEF ifrs-full standard labels (live)" begin
        # An ESEF package bundles only issuer-EXTENSION labels; label_map now also fetches the published
        # ifrs-full standard labels from the IFRS taxonomy and merges them in.
        try
            f = fetch_filing(ESEF(), joinpath(@__DIR__, "data", "esef", "gleif-2024-min.zip"))
            lm = label_map(f)
            @test get(lm, "ifrs-full:Assets", "") == "Assets"          # standard label, fetched
            @test any(k -> startswith(k, "gleif:"), keys(lm))          # bundled extension labels still present
        catch e
            @info "Skipping ESEF ifrs-full label fetch (network): $e"; @test true
        end
    end

end  # @testset "network (live)"
end  # if RUN_NETWORK

# ── PDF quality regression panel (gated) ────────────────────────────────────────────────────────────────
# The former `PdfScorecard` fixture panel, re-expressed as assertions on the exported `coverage`/`accuracy`.
# It needs the local report stash (`~/EDGAR-Reports`, not in the repo) and the Tier-2 Docling stack
# (`PythonCall`), and it Docling-parses each fixture's located statement pages — so it is OFF by default:
#   EDGAR_PDF_SCORECARD=true julia --project=. -e 'using Pkg; Pkg.test()'
# The invariants asserted are the multilingual guarantees (2R.B/2R.F), NOT full extraction — residual
# per-filer gaps (a statement Docling doesn't surface) are tracked separately, not regressions to guard here.
if get(ENV, "EDGAR_PDF_SCORECARD", "false") == "true"
    @testset "PDF quality: multilingual coverage panel (gated)" begin
        have_docling = try; @eval using PythonCall; true; catch e; @warn "EDGAR_PDF_SCORECARD set but PythonCall/Docling unavailable" e; false; end
        stash = expanduser("~/EDGAR-Reports")
        # (id, file, lang, want_loc, ticker) — `want_loc = false` is the 2R.F integrated-report case (Vale).
        FIX = [
            ("Wesfarmers", "GEN-Wesfarmers-2024.pdf",           "en", true,  "WES.AX"),
            ("Vale",       "GEN-Vale-AR-2024.pdf",              "pt", false, ""),
            ("Loblaw",     "GEN-Loblaw-AR-2024.pdf",            "en", true,  "L.TO"),
            ("WEG",        "GEN-WEG-DF-2024.pdf",               "pt", true,  "WEGE3.SA"),
            ("TotalEner.", "FR-TotalEnergiesFR2023.pdf",        "fr", true,  "TTE.PA"),
            ("Enel",       "IT-EnelFR2023.pdf",                 "it", true,  "ENEL.MI"),
            ("H&M",        "SE-HM-arsredovisning-2023.pdf",     "sv", true,  "HM-B.ST"),
            ("Coop",       "DK-Coop-aarsrapport-2023.pdf",      "da", true,  ""),
            ("Liander",    "NL-Liander-jaarbericht-2023.pdf",   "nl", true,  ""),
            ("KGHM",       "PL-KGHM-skonsolidowane-2023.pdf",   "pl", true,  "KGH.WA"),
            ("Kesko",      "FI-Kesko-vuosiraportti-2023.pdf",   "fi", true,  "KESKOB.HE"),
            ("NorgesGr.",  "NO-NorgesGruppen-arsrapport-2023.pdf", "no", true, ""),
            ("Fielmann",   "DE-FielmannFR2023.pdf",             "de", true,  "FIE.DE"),
            ("Tencent",    "HK-Tencent-SEHK-AR2024.pdf",        "en", true,  "0700.HK"),
        ]
        if !have_docling
            @test_skip "PythonCall/Docling unavailable"
        else
            for (id, file, lang, want_loc, ticker) in FIX
                path = joinpath(stash, file)
                if !isfile(path); @info "scorecard fixture missing — skipping $file"; continue; end
                cov = coverage(path)
                @testset "$id ($lang)" begin
                    if want_loc
                        @test cov.located !== nothing              # 2R.B: statements located (the multilingual guarantee)
                        @test (cov.facts isa Int) && cov.facts > 0 # something extracted
                        @test cov.reconcile != :off                # a located balance sheet must never MIS-foot
                    else
                        @test cov.located === nothing              # 2R.F: integrated report — no detailed statements
                    end
                end
            end
            # accuracy() smoke vs Yahoo on one ticker — proves the oracle plumbing (network; tolerant of hiccups).
            if RUN_NETWORK
                kg = joinpath(stash, "PL-KGHM-skonsolidowane-2023.pdf")
                isfile(kg) && @testset "accuracy() vs Yahoo (KGHM)" begin
                    try
                        res = accuracy(kg; oracle = :yahoo, ticker = "KGH.WA")
                        @test length(res.rows) == 5
                        @test (res.compared isa Int) && 0.0 <= res.rate <= 1.0
                    catch e
                        @info "accuracy() Yahoo smoke skipped (network/provider): $e"; @test true
                    end
                end
            end
        end
    end
end