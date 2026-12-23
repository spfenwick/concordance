-- Says that a test was skipped, and why. With CONCORDANCE_NO_SKIP=1 (set in
-- CI, which installs all the tests need) that's an error: a test that
-- quietly stopped running would look like one that passes.
return function(name, why)
    if os.getenv("CONCORDANCE_NO_SKIP") == "1" then
        io.stderr:write(name, ": can't run (", why, "), and CONCORDANCE_NO_SKIP is set\n")
        os.exit(1)
    end
    print(name .. ": skipped (" .. why .. ")")
end
