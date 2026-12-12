# Keep the TAP plan, failures and diagnostics. A partial run is not a pass.
/^1\.\.[0-9]+/ { planned = substr($0, 4) + 0 }
/^ok / {
    if ($0 ~ / # skip( |$)/) skipped++
    else passed++
    next
}
/^not ok / { failed++ }
{ print }
END {
    printf "Bats: %d passed, %d failed, %d skipped\n", passed, failed, skipped
    if (!planned || failed || passed + skipped != planned) exit 1
}
