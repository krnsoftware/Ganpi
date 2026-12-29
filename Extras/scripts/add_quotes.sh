#!/bin/sh
# Quote each input line, escaping backslashes and double quotes.
LC_ALL=C /usr/bin/awk '{
    printf "\""
    for (i = 1; i <= length($0); i++) {
        c = substr($0, i, 1)
        if (c == "\\" || c == "\"") printf "\\"
        printf "%s", c
    }
    printf "\"\n"
}'
