#!/usr/bin/env python3
"""Emit and verify the fixed WidgetKit actions for the personal CLI build.
Xcode's metadata processor is not part of Command Line Tools. This manifest contains
only non-discoverable, parameterless AppIntent declarations for the music widget.
"""
from pathlib import Path
import json, re, subprocess, sys

widget = Path(sys.argv[1])
source = Path(__file__).resolve().parents[1] / 'Widgets'
module = 'MaxMusicWidgets'
pattern = r'struct (\w+): AppIntent \{\s+static var title: LocalizedStringResource = "([^"]+)"'
declarations = re.findall(pattern, (source / 'MusicWidget.swift').read_text())
expected = {'PauseMusicIntent', 'ResumeMusicIntent', 'NextMusicIntent', 'OpenMusicIntent'}
if len(declarations) != len(expected) or {name for name,_ in declarations} != expected:
    raise SystemExit('Widget intent declarations do not match the bounded command catalog.')
symbols = subprocess.run(['/usr/bin/nm', '-j', str(widget/'Contents/MacOS/MaxMusicWidgets')],
                         check=True, capture_output=True, text=True).stdout
symbols = subprocess.run(['/usr/bin/swift', 'demangle', '--compact'], input=symbols,
                         check=True, capture_output=True, text=True).stdout
metadata = set(re.findall(r'^type metadata for (\S+)$', symbols, flags=re.MULTILINE))
actions = {}
for name,title in declarations:
    mangled = f'{len(module)}{module}{len(name)}{name}V'
    if f'{module}.{name}' not in metadata:
        raise SystemExit(f'Widget intent type metadata missing: {name}')
    actions[name] = {
        'assistantDefinedSchemaTraits':[], 'assistantDefinedSchemas':[],
        'authenticationPolicy':0, 'isAuthPolExplicit':False,
        'availabilityAnnotations':{'LNPlatformNameWildcard':{'introducedVersion':'*'}},
        'effectiveBundleIdentifiers':[],
        'fullyQualifiedTypeName':f'{module}.{name}', 'identifier':name,
        'isDiscoverable':False, 'mangledTypeName':mangled, 'mangledTypeNameV2':mangled,
        'mangledTypeNameByBundleIdentifier':{}, 'mangledTypeNameByBundleIdentifierV2':{},
        'openAppWhenRun':False, 'outputFlags':0, 'parameters':[], 'presentationStyle':0,
        'requiredCapabilities':[], 'supportedModes':1,
        'systemProtocolMetadata':[], 'systemProtocolMetadataV2':[], 'systemProtocols':[],
        'title':{'alternatives':[],'key':title}, 'typeSpecificMetadata':[],
        'visibilityMetadata':{'assistantOnly':False,'isDiscoverable':False}
    }
result = {
    'actions':actions, 'assistantEntities':[], 'assistantIntentNegativePhrases':[],
    'assistantIntents':[], 'autoShortcuts':[], 'entities':{}, 'enums':[],
    'generator':{'name':'MaxMusic CLI','version':'1'}, 'negativePhrases':[],
    'queries':{}, 'shortcutTileColor':14, 'version':1
}
target = widget/'Contents/Resources/Metadata.appintents/extract.actionsdata'
target.parent.mkdir(parents=True,exist_ok=True)
target.write_text(json.dumps(result,ensure_ascii=False,sort_keys=True,separators=(',',':'))+'\n')
print(f'Widget actions: {len(declarations)} declarations and runtime type symbols verified.')
