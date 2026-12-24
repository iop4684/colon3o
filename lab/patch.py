import sys,pathlib
p=pathlib.Path(sys.argv[1])/'project.yml'; s=p.read_text()
assert '    scheme: {}\n' in s
s=s.replace('    scheme: {}\n','    scheme:\n      testTargets: [NavUITests]\n')
s+='''
  NavUITests:
    type: bundle.ui-testing
    platform: iOS
    sources: [UITests]
    dependencies:
      - target: colon3
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.iop4684.colon3o.lab
        GENERATE_INFOPLIST_FILE: YES
        SWIFT_VERSION: "5.0"
        TARGETED_DEVICE_FAMILY: "1"
'''
p.write_text(s)
