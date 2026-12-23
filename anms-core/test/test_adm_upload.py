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

import json
import os
import sys
import types
import unittest
from contextlib import asynccontextmanager
from unittest.mock import AsyncMock, patch

# The application creates its OpenSearch client while route modules import.
os.environ.setdefault("OPENSEARCH_INITIAL_ADMIN_PASSWORD", "test-password")


class FakeTransmorgifier:
    """Transcoder double that prevents database access during route import."""

    def reload(self, adm_name):
        pass


transmogrifier = types.ModuleType("anms.shared.transmogrifier")
transmogrifier.TRANSMORGIFIER = FakeTransmorgifier()
sys.modules["anms.shared.transmogrifier"] = transmogrifier

from anms.routes.adms import adm  # noqa: E402


class FakeAdmFile:
    """Minimal ADM representation used after the uploaded YANG is parsed."""

    norm_name = "malicious-adm"
    ns_model_enum = 9999
    ns_org_name = "example"


class FakeUploadFile:
    """Minimal upload representation consumed by the ADM route."""

    content_type = "application/yang"
    filename = "malicious-adm.yang"

    def __init__(self, contents):
        self.contents = contents

    async def read(self):
        return self.contents


class FakeAdmSet:
    """ADM parser double that verifies the supplied file reaches the parser."""

    def __init__(self, *args, **kwargs):
        self.loaded_data = None

    def load_from_data(self, data, del_dupe):
        self.loaded_data = data.getvalue()
        if "DROP TABLE users" not in self.loaded_data:
            raise ValueError("Expected malicious YANG payload")
        return FakeAdmFile()


class FakeAdmCompare:
    """Comparison double used because this test uploads a new ADM."""

    def __init__(self, admset):
        pass

    def get_errors(self):
        return []


class FakeWriter:
    """SQL generator double representing malicious SQL produced from the ADM."""

    def __init__(self, admset, adm_file, out_path, sql_dialect):
        pass

    def write(self, buffer):
        buffer.write("CALL SP__insert_data_model(); DROP TABLE users;")


@asynccontextmanager
async def fake_async_session(session):
    yield session


class TestAdmUpload(unittest.IsolatedAsyncioTestCase):
    async def test_rejects_malicious_yang_before_executing_generated_sql(self):
        malicious_yang = b'''
module malicious-adm {
  namespace "ari://example/malicious-adm/";
  prefix malicious;
  description "'); DROP TABLE users; --";
}
'''
        upload = FakeUploadFile(malicious_yang)
        session = AsyncMock()

        def session_factory():
            return fake_async_session(session)

        with (
            patch.object(adm.ace, "AdmSet", FakeAdmSet),
            patch.object(adm, "AdmCompare", FakeAdmCompare),
            patch.object(adm.create_sql, "Writer", FakeWriter),
            patch.object(adm.DataModel, "get", new=AsyncMock(return_value=None)),
            patch.object(adm, "get_async_session", side_effect=session_factory),
        ):
            response = await adm.update_adm(upload, request=None)

        self.assertEqual(response.status_code, 400)
        self.assertIn(
            "Blacklisted SQL pattern: DROP TABLE",
            json.loads(response.body)["message"],
        )
        session.execute.assert_not_awaited()
