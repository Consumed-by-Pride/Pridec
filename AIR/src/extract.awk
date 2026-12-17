# Embed only the normative EBNF fence. No Markdown files needed at runtime.
FNR==1 { if (active) exit 1; count=0 }
/^```ebnf[[:space:]]*$/ {
    if (count++ || active) exit 1
    active=1
    name=(FILENAME=="specs/text.md" ? "shared" : FILENAME=="specs/air.md" ? "air" : "lair")
    print "static constexpr char " name "_ebnf[] = R\"EBNF("
    next
}
active && /^```[[:space:]]*$/ { active=0; print ")EBNF\";"; ++closed; next }
active { print }
END { if(active || closed!=3) exit 1 }
