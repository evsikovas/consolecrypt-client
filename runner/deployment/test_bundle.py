import importlib.util,json,os,tempfile,unittest
from pathlib import Path
from unittest.mock import patch
spec=importlib.util.spec_from_file_location('service_bundle',Path(__file__).with_name('bundle.py'));bundle=importlib.util.module_from_spec(spec);spec.loader.exec_module(bundle)
class BundleTests(unittest.TestCase):
 def test_reviewed_runtime_pins_match_their_identity(self):
  from consolecrypt_runner.probe import IDENTITY_FIELDS,PACKAGES
  from consolecrypt_runner.protocol import encode
  deployment=Path(__file__).parent;root=deployment.parents[1]
  paths=[root/'client/rust/automation-core/src/vault_validation/runtime-pin-v1.json',*deployment.glob('*-runtime.json')]
  for path in paths:
   expected=json.loads(path.read_bytes());machine=expected['machine'];major,minor,_=expected['python'].split('.')
   lock=json.loads((root/f'runner/src/consolecrypt_runner/environments/linux-{machine}-py{major}{minor}.json').read_bytes())
   packages={name:{'expected':lock['packages'].get(name.lower()),'actual':lock['packages'].get(name.lower()),'compatible':name.lower() in lock['packages']} for name in PACKAGES}
   identity={'helper':expected.get('helper','0.1.0'),'protocol':expected.get('protocol',1),'python':expected['python'],
    'system':expected['system'],'machine':machine,'packages':packages,'installed':lock['packages'],
    'helper_digest':expected['helper_digest'],'dependency_lock':expected['dependency_lock'],
    'dependency_files_digest':expected['dependency_files_digest']}
   self.assertEqual(set(identity),set(IDENTITY_FIELDS))
   with self.subTest(path=path.name):self.assertEqual(bundle.hashlib.sha256(encode(identity)).hexdigest(),expected['environment_digest'])
 def test_existing_portable_verifier_is_unchanged_and_arm_schema_rejects_mismatches(self):
  from build_portable import generate_verifier
  import hashlib
  deployment=Path(__file__).parent
  original=generate_verifier(deployment,'x86_64')
  self.assertEqual(hashlib.sha256(original).hexdigest(),
                   '5c40e02891151ee9a674d9f660252e709234126fbca903380944331ba1618fc8')
  namespace={'__name__':'portable_verifier'}
  exec(generate_verifier(deployment,'aarch64'),namespace)
  with tempfile.TemporaryDirectory() as work:
   metadata,_=self.fixture(Path(work))
   metadata['target'].update(arch='aarch64',distribution='portable',distributionVersion='1')
   metadata['runtime']['python']='3.13.18'
   parse=namespace['read_metadata']
   self.assertEqual(parse(json.dumps(metadata).encode()),metadata)
   for change in (dict(arch='armv7l'),dict(arch='arm64'),dict(minSystemd=250),dict(system='Darwin')):
    bad=dict(metadata,target=metadata['target']|change)
    with self.subTest(change=change):self.assertRaises(ValueError,parse,json.dumps(bad).encode())
 def test_ubuntu_managed_install_pins_deps_and_keeps_immutable_verifier(self):
  from build_service import managed_ubuntu
  with tempfile.TemporaryDirectory() as own:
   install=Path(own);root=install/'bundle';root.mkdir();value,manifest=self.fixture(root)
   pin=json.loads(Path(__file__).with_name('ubuntu24-x86_64-runtime.json').read_bytes())
   value['runtime'].update(helperDigest=pin['helper_digest'],dependencyLock=pin['dependency_lock'])
   manifest.write_text(json.dumps(value));original=bundle.sha(manifest);verifier=bundle.sha(root/'bundle.py')
   self.assertRaises(ValueError,managed_ubuntu,install,'a'*64)
   self.assertEqual(bundle.sha(manifest),original)
   digest=managed_ubuntu(install,original);reviewed=bundle.verify(root,digest)
   self.assertNotEqual(digest,original);self.assertEqual(bundle.sha(root/'bundle.py'),verifier)
   self.assertEqual(reviewed['runtime']['environmentDigest'],pin['environment_digest'])
   self.assertEqual((install/'ubuntu_apparmor.py').read_bytes(),
                    (Path(__file__).resolve().parents[1]/'setup'/'ubuntu_apparmor.py').read_bytes())
   for name in ('consolecrypt-service@.service','consolecrypt-service-retention@.service'):
    self.assertIn('DynamicUser=yes',(root/name).read_text().splitlines())
   lock=(install/'requirements-linux-x86_64-py312.lock').read_bytes().replace(b'\r\n',b'\n')
   self.assertEqual(bundle.hashlib.sha256(lock).hexdigest(),pin['dependency_lock'])
 def test_actual_elf_machine_bytes_select_only_amd64_or_arm64(self):
  with tempfile.TemporaryDirectory() as own:
   path=Path(own)/'node'
   for machine,arch in ((62,'x86_64'),(183,'aarch64')):
    header=bytearray(20);header[:6]=b'\x7fELF\x02\x01';header[18:20]=machine.to_bytes(2,'little');path.write_bytes(header)
    with patch.object(bundle.subprocess,'check_output',return_value='Name: GLIBC_2.34\n'):
     self.assertEqual(bundle.elf_identity(path),{'arch':arch,'minGlibc':'2.34'})
   header[18:20]=(40).to_bytes(2,'little');path.write_bytes(header)
   with patch.object(bundle.subprocess,'check_output') as external:
    self.assertRaises(ValueError,bundle.elf_identity,path);external.assert_not_called()
 def test_arm_metadata_is_distinct_and_unknown_architecture_stays_denied(self):
  with tempfile.TemporaryDirectory() as own:
   value,_=self.fixture(Path(own));value['target']['arch']='aarch64'
   self.assertEqual(bundle.read_metadata(json.dumps(value).encode())['target']['arch'],'aarch64')
   value['target']['arch']='arm64';self.assertRaises(ValueError,bundle.read_metadata,json.dumps(value).encode())
 def fixture(self,root):
  for name in bundle.FIXED:(root/name).write_bytes(('owned fixture '+name).encode())
  value={'version':1,'kind':bundle.KIND,'nativeVersion':'0.1.0','sourceRevision':'1'*40,'cargoLockSha256':'2'*64,'runtimePinSha256':'3'*64,
   'target':{'system':'Linux','arch':'x86_64','libc':'glibc','minGlibc':'2.34','distribution':'ubuntu','distributionVersion':'24.04','minSystemd':255},
   'runtime':{'prefix':'/opt/cc-runtime','python':'3.12.3','environmentDigest':'4'*64,'helperDigest':'5'*64,'dependencyFilesDigest':'6'*64,'dependencyLock':'7'*64},
   'files':{name:{'sha256':bundle.sha(root/name),'bytes':(root/name).stat().st_size} for name in bundle.FIXED}}
  path=root/'bundle.json';path.write_text(json.dumps(value));return value,path
 def test_exact_owned_package_data_roundtrip_no_install_or_grant(self):
  with tempfile.TemporaryDirectory() as own:
   root=Path(own);value,path=self.fixture(root);self.assertEqual(bundle.verify(root,bundle.sha(path)),value)
 def test_future_and_unknown_metadata_preserved(self):
  with tempfile.TemporaryDirectory() as own:
   root=Path(own);value,path=self.fixture(root)
   for candidate in [dict(value,version=2),dict(value,approved=True),dict(value,version=True)]:
    path.write_text(json.dumps(candidate));before=path.read_bytes();self.assertRaises(ValueError,bundle.verify,root,bundle.sha(path));self.assertEqual(path.read_bytes(),before)
 def test_decoded_duplicate_rejected_before_destination_work(self):
  self.assertRaises(ValueError,bundle.read_metadata,b'{"version":1,"ver\\u0073ion":1}')
 def test_pointer_is_closed_versioned_routing_data_and_never_repaired(self):
  raw=b'{"version":1,"bundle":"'+b'a'*64+b'"}'
  self.assertEqual(bundle.read_pointer(raw),{'version':1,'bundle':'a'*64})
  for value in (raw.replace(b'1',b'2',1),raw.replace(b'1',b'true',1),raw[:-1]+b',"approved":true}',raw[:-1]+b',"ver\\u0073ion":1}',raw.replace(b'a'*64,b'../outside'),raw+b' '*4096):
   original=bytes(value);self.assertRaises(ValueError,bundle.read_pointer,value);self.assertEqual(value,original)
 def test_traversal_and_quota_rejected_without_writing(self):
  with tempfile.TemporaryDirectory() as own:
   root=Path(own);value,path=self.fixture(root);value['files']['../outside']={'bytes':1,'sha256':'1'*64};path.write_text(json.dumps(value));self.assertRaises(ValueError,bundle.verify,root,bundle.sha(path));self.assertFalse((root.parent/'outside').exists())
   del value['files']['../outside'];value['files']['cc-service-node']['bytes']=64*1024*1024+1;path.write_text(json.dumps(value));self.assertRaises(ValueError,bundle.verify,root,bundle.sha(path))
 def test_extra_entry_and_tamper_never_silently_drop_bytes(self):
  with tempfile.TemporaryDirectory() as own:
   root=Path(own);_,path=self.fixture(root);extra=root/'future';extra.write_bytes(b'preserve');self.assertRaises(ValueError,bundle.verify,root,bundle.sha(path));self.assertEqual(extra.read_bytes(),b'preserve');extra.unlink();(root/'cc-service-node').write_bytes(b'changed');self.assertRaises(ValueError,bundle.verify,root,bundle.sha(path))
 def test_actual_hardlink_is_rejected(self):
  with tempfile.TemporaryDirectory() as own:
   root=Path(own);_,path=self.fixture(root);os.link(root/'LICENSE',root/'linked');self.assertRaises(ValueError,bundle.verify,root,bundle.sha(path))
if __name__=='__main__':unittest.main(verbosity=2)
