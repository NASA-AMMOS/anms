#!/usr/bin/env python3
# -*- coding: utf-8 -*-
#
# Copyright (c) 2026 The Johns Hopkins University Applied Physics
# Laboratory LLC.
#
# This file is part of the Asynchronous Network Management System (ANMS).
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#     http://www.apache.org/licenses/LICENSE-2.0
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# This work was performed for the Jet Propulsion Laboratory, California
# Institute of Technology, sponsored by the United States Government under
# the prime contract 80NM0018D0004 between the Caltech and NASA under
# subcontract 1658085.
#

import re
import unicodedata
from typing import Union

SQL_BLACKLIST = [
    r"\bDROP\s+TABLE\b",
    r"\bDROP\s+DATABASE\b",
    r"\bTRUNCATE\s+TABLE\b",
    r"\bALTER\s+TABLE\b",
    r"\bDELETE\s+FROM\b",
    r"\bUNION\s+(ALL\s+)?SELECT\b",
    r"\bEXEC(UTE)?\b",
    r"\bGRANT\b",
    r"\bREVOKE\b",
    r"/\*",
    r"\*/",
    r"\<",
    r"\>"
    r"\%0A",
    r"\%0D",
    r"\%00",
]

SQL_PATTERN = re.compile(
    "|".join(SQL_BLACKLIST),
    re.IGNORECASE
)


def validate_encoding(value: Union[str, bytes],
                      ascii_only: bool = True) -> str:

    # Reject invalid UTF-8 byte sequences
    if isinstance(value, bytes):
        value = value.decode("utf-8", errors="strict")

    # Reject invalid Unicode, including unpaired surrogates
    value.encode("utf-8", errors="strict")

    # Reject Unicode replacement characters
    if "\ufffd" in value:
        raise ValueError("Unicode replacement character detected")

    # Reject hidden and unexpected control characters
    for char in value:
        category = unicodedata.category(char)

        if category.startswith("C") and char not in "\n\r\t":
            raise ValueError(
                f"Invalid character: U+{ord(char):04X}"
            )

    # Reject non-ASCII characters in SQL structure
    if ascii_only and not value.isascii():
        raise ValueError("Non-ASCII characters detected")

    return value


def validate_sql(sql: Union[str, bytes]) -> str:

    # Validate encoding first
    sql = validate_encoding(sql)

    # Check for blacklisted SQL patterns
    match = SQL_PATTERN.search(sql)

    if match:
        raise ValueError(
            f"Blacklisted SQL pattern: {match.group()}"
        )

    return sql

