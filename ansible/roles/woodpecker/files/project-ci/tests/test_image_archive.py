import hashlib
import io
import json
from pathlib import Path
import tarfile
import tempfile
import unittest
from test_project_resources import load


class ImageArchiveTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.verifier = load('wpci-verify-image-archive')

    def archive(self, path, *, wrong_config=False, wrong_registry=False, duplicate=False):
        config = b'{"architecture":"amd64","os":"linux"}'
        config_id = 'sha256:' + hashlib.sha256(config).hexdigest()
        manifest = json.dumps({'schemaVersion': 2, 'config': {'digest': config_id}}).encode()
        manifest_id = 'sha256:' + hashlib.sha256(manifest).hexdigest()
        registry = json.dumps({'schemaVersion': 2, 'manifests': [{'digest': manifest_id,
                               'platform': {'os': 'linux', 'architecture': 'amd64'}}]}).encode()
        registry_id = 'sha256:' + hashlib.sha256(registry).hexdigest()
        index = {'manifests': [{'digest': 'sha256:' + '0' * 64 if wrong_registry else registry_id,
                 'annotations': {'io.containerd.image.name': 'docker.io/library/busybox:1.37'}}]}
        entries = {'index.json': json.dumps(index).encode(),
                   'manifest.json': json.dumps([{'Config': 'config.json', 'RepoTags': ['busybox:1.37']}]).encode(),
                   'config.json': b'{}' if wrong_config else config,
                   'blobs/sha256/' + registry_id[7:]: registry,
                   'blobs/sha256/' + config_id[7:]: config,
                   'blobs/sha256/' + manifest_id[7:]: manifest}
        with tarfile.open(path, 'w') as archive:
            for name, content in entries.items():
                info = tarfile.TarInfo(name); info.size = len(content)
                archive.addfile(info, io.BytesIO(content))
            if duplicate:
                info = tarfile.TarInfo('config.json'); info.size = len(config)
                archive.addfile(info, io.BytesIO(config))
        return {'busybox:1.37': registry_id}

    def test_both_archive_formats_match_pinned_identity(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'images.tar'
            expected = self.archive(path)
            self.verifier.verify_archive(path, expected)

    def test_retagged_or_ambiguous_archive_is_rejected(self):
        for change in [{'wrong_config': True}, {'wrong_registry': True}, {'duplicate': True}]:
            with self.subTest(change=change), tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / 'images.tar'
                expected = self.archive(path, **change)
                with self.assertRaises(ValueError):
                    self.verifier.verify_archive(path, expected)

    def test_cache_receipt_rejects_changed_archive_and_other_pins(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'images.tar'
            expected = self.archive(path)
            registry = expected['busybox:1.37']
            pairs = ['busybox:1.37@' + registry]
            receipt = self.verifier.receipt_for_archive(path, pairs)
            self.verifier.verify_receipt(path, receipt, [pairs[0]])
            with self.assertRaises(ValueError):
                self.verifier.verify_receipt(path, receipt, ['busybox:1.37@sha256:' + '0' * 64])
            with path.open('ab') as stream:
                stream.write(b'changed archive bytes')
            with self.assertRaises(ValueError):
                self.verifier.verify_receipt(path, receipt, [pairs[0]])
