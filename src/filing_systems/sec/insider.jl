# Insider transactions — Forms 3, 4 and 5 (and their amendments), the statements of beneficial ownership that
# officers, directors and 10% owners file under Section 16 of the Exchange Act. Each is an XML
# `ownershipDocument` (the EDGAR Ownership XML Technical Specification): Table I lists non-derivative securities
# (shares), Table II derivative ones (options, RSUs, warrants), each as transactions (Forms 4 and 5) or
# holdings (Form 3, and holdings reported beside transactions). This parses one into a row table, one row per
# line of either table. 🔵 SEC-specific (fetch); the parser itself works on any ownership XML text.

# The transaction codes of Table I, Column 3 and Table II, Column 4, as the General Instructions of Form 4
# (section 8, Transaction Codes) define them.
const INSIDER_CODES = Dict(
    "P" => "Open market or private purchase of non-derivative or derivative security",
    "S" => "Open market or private sale of non-derivative or derivative security",
    "V" => "Transaction voluntarily reported earlier than required",
    "A" => "Grant, award or other acquisition pursuant to Rule 16b-3(d)",
    "D" => "Disposition to the issuer of issuer equity securities pursuant to Rule 16b-3(e)",
    "F" => "Payment of exercise price or tax liability by delivering or withholding securities incident to the receipt, exercise or vesting of a security issued in accordance with Rule 16b-3",
    "I" => "Discretionary transaction in accordance with Rule 16b-3(f) resulting in acquisition or disposition of issuer securities",
    "M" => "Exercise or conversion of derivative security exempted pursuant to Rule 16b-3",
    "C" => "Conversion of derivative security",
    "E" => "Expiration of short derivative position",
    "H" => "Expiration (or cancellation) of long derivative position with value received",
    "O" => "Exercise of out-of-the-money derivative security",
    "X" => "Exercise of in-the-money or at-the-money derivative security",
    "G" => "Bona fide gift",
    "L" => "Small acquisition under Rule 16a-6",
    "W" => "Acquisition or disposition by will or the laws of descent and distribution",
    "Z" => "Deposit into or withdrawal from voting trust",
    "J" => "Other acquisition or disposition",
    "K" => "Transaction in equity swap or instrument with similar characteristics",
    "U" => "Disposition pursuant to a tender of shares in a change of control transaction",
)

# One row of `insider_transactions`: the filing's header (form, issuer, owners) repeated on every line of its tables.
const InsiderRow = @NamedTuple{
    form::String, accession::String, period::Union{Date,Missing},
    issuer_cik::String, issuer::String, ticker::String,
    owner_cik::String, owner::String, relationship::String, officer_title::String,
    plan_10b5_1::Union{Bool,Missing},
    derivative::Bool, holding::Bool, security::String,
    date::Union{Date,Missing}, code::String, code_meaning::String, equity_swap::Union{Bool,Missing},
    acquired_disposed::String, shares::Union{Float64,Missing}, price::Union{Float64,Missing},
    shares_after::Union{Float64,Missing}, ownership::String, nature::String,
    exercise_price::Union{Float64,Missing}, exercise_date::Union{Date,Missing}, expiration_date::Union{Date,Missing},
    underlying::String, underlying_shares::Union{Float64,Missing},
    footnotes::String}

# Internal: the stripped text of the first node at `path` under `node`, or "" when there is none.
function _own_text(node, path::AbstractString)
    n = EzXML.findfirst(path, node)
    return n === nothing ? "" : String(strip(EzXML.nodecontent(n)))
end

# Internal: the `<value>` of a field (e.g. `transactionShares`), which a filer may leave out and explain in a footnote.
_own_value(node, path::AbstractString) = _own_text(node, "$path/value")

_own_number(s::AbstractString) = isempty(s) ? missing : something(tryparse(Float64, replace(s, "," => "")), missing)
_own_date(s::AbstractString) = length(s) >= 10 ? something(tryparse(Date, s[1:10]), missing) : missing
function _own_bool(s::AbstractString)
    v = lowercase(s)
    return v in ("1", "true") ? true : v in ("0", "false") ? false : missing
end

# Internal: the footnotes a line refers to, in order of first reference, each as "F1: text", one per line.
function _own_footnotes(node, texts::Dict{String,String})
    ids = String[]
    for n in EzXML.findall(".//footnoteId", node)
        id = n["id"]
        id in ids || push!(ids, id)
    end
    return join(("$id: $(get(texts, id, ""))" for id in ids), "\n")
end

"""
    parse_insider_transactions(xml::AbstractString; accession="") -> Vector{NamedTuple}

Parse the XML of a Form 3, 4 or 5 (an `ownershipDocument`) into a row table, one row per line of Table I
(non-derivative securities) and Table II (derivative securities), transactions and holdings alike. See
[`insider_transactions`](@ref) for the columns; `accession` is copied into each row.
"""
function parse_insider_transactions(xml::AbstractString; accession::AbstractString="")
    root = EzXML.root(EzXML.parsexml(xml))
    EzXML.nodename(root) == "ownershipDocument" || throw(ArgumentError("not an ownership document (Form 3, 4 or 5): the root element is <$(EzXML.nodename(root))>"))
    texts = Dict(n["id"] => String(strip(replace(EzXML.nodecontent(n), r"\s+" => " "))) for n in EzXML.findall("footnotes/footnote", root))

    # A joint filing has several reporting owners, who report the same lines: their names and CIKs are joined
    # with "; ", and the relationship is that of any of them, so that the lines are not counted once per owner.
    owners = EzXML.findall("reportingOwner", root)
    joined(path) = join(filter(!isempty, [_own_text(o, path) for o in owners]), "; ")
    flags = [("isDirector", "Director"), ("isOfficer", "Officer"), ("isTenPercentOwner", "10% Owner"), ("isOther", "Other")]
    relationship = join([label for (tag, label) in flags if any(o -> _own_bool(_own_text(o, "reportingOwnerRelationship/$tag")) === true, owners)], "; ")
    header = (form = _own_text(root, "documentType"), accession = String(accession),
              period = _own_date(_own_text(root, "periodOfReport")),
              issuer_cik = _own_text(root, "issuer/issuerCik"), issuer = _own_text(root, "issuer/issuerName"),
              ticker = _own_text(root, "issuer/issuerTradingSymbol"),
              owner_cik = joined("reportingOwnerId/rptOwnerCik"), owner = joined("reportingOwnerId/rptOwnerName"),
              relationship, officer_title = joined("reportingOwnerRelationship/officerTitle"),
              plan_10b5_1 = _own_bool(_own_text(root, "aff10b5One")))

    rows = InsiderRow[]
    for (table, derivative) in (("nonDerivativeTable", false), ("derivativeTable", true))
        for line in EzXML.findall("$table/*", root)
            kind = EzXML.nodename(line)
            endswith(kind, "Transaction") || endswith(kind, "Holding") || continue
            code = _own_text(line, "transactionCoding/transactionCode")
            push!(rows, InsiderRow(merge(header, (;
                derivative = derivative, holding = endswith(kind, "Holding"),
                security = _own_value(line, "securityTitle"),
                date = _own_date(_own_value(line, "transactionDate")),
                code = code, code_meaning = get(INSIDER_CODES, code, ""),
                equity_swap = _own_bool(_own_text(line, "transactionCoding/equitySwapInvolved")),
                acquired_disposed = _own_value(line, "transactionAmounts/transactionAcquiredDisposedCode"),
                shares = _own_number(_own_value(line, "transactionAmounts/transactionShares")),
                price = _own_number(_own_value(line, "transactionAmounts/transactionPricePerShare")),
                shares_after = _own_number(_own_value(line, "postTransactionAmounts/sharesOwnedFollowingTransaction")),
                ownership = _own_value(line, "ownershipNature/directOrIndirectOwnership"),
                nature = _own_value(line, "ownershipNature/natureOfOwnership"),
                exercise_price = _own_number(_own_value(line, "conversionOrExercisePrice")),
                exercise_date = _own_date(_own_value(line, "exerciseDate")),
                expiration_date = _own_date(_own_value(line, "expirationDate")),
                underlying = _own_value(line, "underlyingSecurity/underlyingSecurityTitle"),
                underlying_shares = _own_number(_own_value(line, "underlyingSecurity/underlyingSecurityShares")),
                footnotes = _own_footnotes(line, texts)))))
        end
    end
    return rows
end

# Internal: the raw XML of an ownership document. EDGAR lists a Form 3/4/5's primary document under the XSL
# stylesheet that renders it as HTML (`xslF345X06/form4.xml`); the same file name without that folder is the XML.
_ownership_xml_url(url::AbstractString) = replace(url, r"/xsl[^/]+/" => "/")

function _fetch_ownership_xml(url::AbstractString)
    raw = _ownership_xml_url(url)
    body = fetch_url(raw)
    body === nothing && error("could not fetch $raw")
    return String(body)
end

"""
    insider_transactions(cik, accession) -> Vector{NamedTuple}
    insider_transactions(f::Filing) -> Vector{NamedTuple}
    insider_transactions(cik; forms=["3", "4", "5"], startdate=nothing, enddate=nothing, from=0) -> Vector{NamedTuple}

The insider transactions and holdings of a Form 3, 4 or 5, or of its amendment (3/A, 4/A, 5/A), as a
Tables.jl *row table*: one row per line of Table I (non-derivative securities: shares) and Table II
(derivative securities: options, restricted stock units, warrants), read from the filing's XML.

Given a `cik` alone, it reads the `forms` that the filer filed or that name it, newest first, from one
page of [`filings_by_cik`](@ref) (up to 100 filings; page with `from`): for a company, those its insiders
filed about it; for a person or fund, those it filed as a reporting owner. Each filing is one request to
the SEC, cached as every fetch of [`fetch_url`](@ref) is. Ask for the amendments on their own,
`forms = ["3/A", "4/A", "5/A"]`: given original forms and amendments together, the SEC's full-text search
returns only the amendments.

Columns:
- `form`, `accession`, `period` (the date of the earliest transaction reported, `periodOfReport`);
- `issuer_cik`, `issuer`, `ticker`;
- `owner_cik`, `owner`, `relationship` (`"Director"`, `"Officer"`, `"10% Owner"`, `"Other"`, joined
  with `"; "`), `officer_title`: in a joint filing, every reporting owner's, joined with `"; "`, since
  they report the same lines;
- `plan_10b5_1`: the box the filer ticks when a transaction was made under a Rule 10b5-1 trading plan
  (`missing` on forms filed before the box existed, in 2023);
- `derivative` (Table II), `holding` (a holding rather than a transaction), `security`;
- `date`, `code` (the transaction code, e.g. `"S"` for a sale, `"M"` for the exercise of a derivative),
  `code_meaning` (its definition in the instructions of Form 4), `equity_swap`;
- `acquired_disposed` (`"A"` or `"D"`), `shares`, `price` (per share), `shares_after` (owned after the
  transaction), `ownership` (`"D"` direct or `"I"` indirect), `nature` (of an indirect ownership);
- for derivative securities: `exercise_price`, `exercise_date`, `expiration_date`, `underlying`,
  `underlying_shares`;
- `footnotes`: the footnotes the line refers to, `"F1: text"` one per line. A value the filer left out
  is `missing` (numbers, dates) or `""` (text), and its footnote usually says why (a weighted average
  price over several trades, an award with no exercise price).

```julia
rows = insider_transactions(320193, "0001140361-26-046868")   # one Form 4 of an Apple officer
rows[1].owner, rows[1].code, rows[1].shares, rows[1].price

apple = insider_transactions(320193; startdate = "2026-10-01")   # the Forms 3, 4 and 5 about Apple since October 2026
sales = filter(r -> r.code == "S", apple)
```
"""
function insider_transactions(cik::Union{Integer,AbstractString}, accession::AbstractString)
    info = _find_filing(cik, accession)
    info === nothing && error("filing $(accession) was not found in $(_normalize_cik(cik))'s submissions history")
    url = "$(_filing_dir(cik, accession))/$(info.primaryDocument)"
    return parse_insider_transactions(_fetch_ownership_xml(url); accession)
end

function insider_transactions(f::Filing)
    xml = occursin("<ownershipDocument", f.content) ? f.content : _fetch_ownership_xml(f.url)
    return parse_insider_transactions(xml; accession = f.ref)
end

function insider_transactions(cik::Union{Integer,AbstractString}; forms=["3", "4", "5"], startdate=nothing, enddate=nothing, from::Int=0)
    filings = filings_by_cik(cik; forms, startdate, enddate, from)
    rows = InsiderRow[]
    for f in filings
        append!(rows, parse_insider_transactions(_fetch_ownership_xml("$(_filing_dir(cik, f.accession))/$(f.document)"); accession = f.accession))
    end
    return rows
end
