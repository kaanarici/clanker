"""Stage only Swift compilation inputs. Never run project scripts or edit the source tree."""
import hashlib, json, subprocess, sys
from pathlib import Path

root, dest, ref = sys.argv[1:4]
dest = Path(dest)
dest.mkdir()
hashes = {}

def source(name):
    rel = f'Sources/ClankerCore/{name}.swift'
    raw = (subprocess.check_output(['git','-C',root,'show',f'{ref}:{rel}'])
           if ref else (Path(root)/rel).read_bytes())
    hashes[rel] = hashlib.sha256(raw).hexdigest()
    return raw.decode()

def part(text, left, right):
    if text.count(left) != 1:
        raise RuntimeError('changed source boundary: '+left)
    start = text.index(left)
    return text[start:text.index(right, start + len(left))]

for name in """Models ModelAdapters HTTPConversation HTTPProviderDialect HTTPStreamTransport
HTTPStreamingModelAdapter HTTPStreamingModelAdapter+StreamParsers InkPen SessionTypes SessionCoordinator StepCheck
ToolCallStream FixtureComputahDriver LiveBudget WidgetCanvas ComputahProtocol""".split():
    (dest/(name+'.swift')).write_text(source(name))

extra = 'import Foundation\nimport CoreGraphics\n'
extra += 'public struct OpenAIResponsesWebSocketAdapter {\n'
extra += part(source('OpenAIResponsesWebSocketAdapter'), '    public static let instructions =', '    let lock = NSLock()') + '}\n'
extra += part(source('HelperOrchestrator'), 'public enum AgentColor:', '\n}\n') + '\n}\n'
extra += part(source('ComputahBridge'), 'public struct ComputahActionReceipt:', '// MARK: - Which Display')
extra += part(source('TranscriptionAndDeixis'), 'public struct DeicticCropAttachment:', 'public struct DeicticPointerResolver:')
scrubber = source('APIKeyStore')
extra += scrubber[scrubber.index('public enum SecretScrubber {'):]
extra += '\nenum LiveCompanionController { static func log(_ line: String) { fatalError(line) } }\n'
(dest/'Types.swift').write_text(extra)
media = source('MediaPipelines')
if len(sys.argv) > 4:
    raw = Path(sys.argv[4]).read_bytes()
    hashes['Sources/ClankerCore/MediaPipelines.swift'] = hashlib.sha256(raw).hexdigest()
    media = raw.decode()
obs = source('LiveCompanionController+Observation')
register = part(obs, '    private func registerScreenshot(', '\n    }\n')+'\n    }'
# Only substitute the source of the pixel buffer. Keep production status transitions, cache
# invalidation, waiter handling and locking. No SCStream is ever started.
delivery = part(media, '        switch status {\n        case .complete:', '\n    }\n')
guard = 'guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }'
if delivery.count(guard) != 1:
    raise RuntimeError('changed sample delivery')
delivery = delivery.replace(guard, 'guard let pb = pixels else { return }')
harness = Path(__file__).with_name('Replay.swift').read_text()
# Use the fast-path branch itself, without starting a stream, dispatching timers or asking
# the OS about permission. On fallback the fixture always fails closed.
warm = part(media, '        if !restricted, let existing =', '        // Start (or switch)')
if 'includeLuma:' in warm:
    jpeg = part(media, '    public func captureDisplaySnapshot(', '\n    }\n')
    full = part(media, '    public func captureDisplayFrame(', '\n    }\n')
    if 'includeLuma: false' not in jpeg or 'includeLuma: true' not in full:
        raise RuntimeError('Unexpected public capture routes')
    warm = '        let includeLuma = false\n' + warm
harness = harness.replace('// WARM', warm)
harness = harness.replace('// DELIVERY', delivery).replace('// REGISTER', register)
(dest/'MediaPipelines.swift').write_text(media+'\n'+harness)
(dest/'sources.json').write_text(json.dumps(hashes,indent=2))
