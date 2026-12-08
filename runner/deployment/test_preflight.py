import copy,importlib.util,unittest
from pathlib import Path
spec=importlib.util.spec_from_file_location('service_host_preflight',Path(__file__).with_name('preflight.py'));m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
class HostTests(unittest.TestCase):
 def test_offline_x86_runtime_requires_managed_service_features_on_el8(self):
  expected, observed = self.facts()
  expected['target'].update(distribution='portable', distributionVersion='3', minGlibc='2.17', minSystemd=239)
  observed.update(distribution='centos', distributionVersion='8.4', libcVersion='2.28', systemd=239)
  m.host(expected, observed)
  self.assertRaises(ValueError, m.host, expected, dict(observed, systemd=232))
  expected['target']['arch'] = 'aarch64'
  self.assertRaises(ValueError, m.host, expected, dict(observed, arch='aarch64'))
 def test_compat_package_requires_its_declared_abi_and_systemd_249(self):
  expected, observed = self.facts()
  expected['target'].update(distribution='portable', distributionVersion='2', minGlibc='2.34', minSystemd=249)
  observed.update(libcVersion='2.35', systemd=249, distributionVersion='22.04')
  m.host(expected, observed)
  for changed in [dict(libcVersion='2.33'), dict(systemd=248)]:
   with self.subTest(changed=changed):
    with self.assertRaises(ValueError):
     m.host(expected, dict(observed, **changed))
  expected['target']['distributionVersion'] = '1'
  with self.assertRaises(ValueError):
   m.host(expected, observed)
 def test_portable_runtime_checks_host_capabilities_independently_of_distro(self):
  expected,observed=self.facts()
  expected['target'].update(distribution='portable',distributionVersion='1',minGlibc='2.39')
  expected['runtime']['python']='3.13.18'
  observed.update(distribution='fedora',distributionVersion='44',libcVersion='2.43',systemd=259,python='3.13.18')
  m.host(expected,observed)
  for mismatch in [dict(libc='musl'),dict(arch='aarch64'),dict(libcVersion='2.38'),dict(systemd=254),dict(python='3.13.5')]:
   with self.subTest(mismatch=mismatch):self.assertRaises(ValueError,m.host,expected,observed|mismatch)
 def test_debian_13_requires_its_own_runtime_arch_and_manager(self):
  expected,observed=self.facts()
  expected['target'].update(distribution='debian',distributionVersion='13',minSystemd=257)
  expected['runtime']['python']='3.13.5'
  observed.update(distribution='debian',distributionVersion='13',systemd=257,python='3.13.5')
  m.host(expected,observed)
  for mismatch in [dict(distributionVersion='12'),dict(arch='aarch64'),dict(systemd=255),dict(python='3.12.3')]:
   with self.subTest(mismatch=mismatch):self.assertRaises(ValueError,m.host,expected,observed|mismatch)
 def test_raspberry_pi_os_64_uses_the_portable_arm_runtime(self):
  expected,observed=self.facts()
  expected['target'].update(arch='aarch64',distribution='portable',distributionVersion='1',minGlibc='2.39')
  expected['runtime']['python']='3.13.18'
  observed.update(arch='aarch64',distribution='debian',distributionVersion='13',systemd=257,libcVersion='2.41',python='3.13.18')
  m.host(expected,observed)
  for mismatch in [dict(arch='armv7l'),dict(arch='x86_64'),dict(libcVersion='2.36'),dict(systemd=252)]:
   with self.subTest(mismatch=mismatch):self.assertRaises(ValueError,m.host,expected,observed|mismatch)
 def test_arm_observation_must_match_declared_arm_not_amd_or_alias(self):
  expected,observed=self.facts();expected['target']['arch']='aarch64';observed['arch']='aarch64';m.host(expected,observed)
  for architecture in ('x86_64','arm64','riscv64'):
   with self.subTest(architecture=architecture):
    self.assertRaises(ValueError,m.host,expected,dict(observed,arch=architecture))
 def test_arm_compatibility_kit_accepts_jammy_and_refuses_older_abi(self):
  expected,observed=self.facts()
  expected['target'].update(arch='aarch64',distribution='portable',distributionVersion='2',minGlibc='2.30',minSystemd=249)
  expected['runtime']['python']='3.13.18'
  observed.update(arch='aarch64',distribution='ubuntu',distributionVersion='22.04',systemd=249,libcVersion='2.35',python='3.13.18')
  m.host(expected,observed)
  for mismatch in [dict(arch='armv7l'),dict(libcVersion='2.29'),dict(systemd=248)]:
   with self.subTest(mismatch=mismatch):self.assertRaises(ValueError,m.host,expected,observed|mismatch)
 def facts(self):
  expected={'target':{'system':'Linux','arch':'x86_64','libc':'glibc','minGlibc':'2.34','distribution':'ubuntu','distributionVersion':'24.04','minSystemd':255},'runtime':{'prefix':'/opt/cc-runtime','python':'3.12.3'}}
  observed={'system':'Linux','arch':'x86_64','libc':'glibc','libcVersion':'2.39','distribution':'ubuntu','distributionVersion':'24.04','systemd':255,'prefix':'/opt/cc-runtime','python':'3.12.3'}
  return expected,observed
 def test_exact_declared_supported_host_and_semantic_glibc_compare(self):
  expected,observed=self.facts();m.host(expected,observed);self.assertGreater(m.version('2.39'),m.version('2.9'));self.assertEqual(m.version('2.34'),m.version('2.34.0'))
 def test_wrong_arch_libc_floor_manager_and_private_interpreter_refused(self):
  expected,observed=self.facts()
  for key,value in [('system','Windows'),('arch','aarch64'),('libc','musl'),('libcVersion','2.33'),('systemd',254),('prefix','/usr'),('python','3.14.0'),('distribution','debian'),('distributionVersion','22.04')]:
   with self.subTest(key=key):bad=dict(observed);bad[key]=value;self.assertRaises(ValueError,m.host,expected,bad)
if __name__=='__main__':unittest.main(verbosity=2)
