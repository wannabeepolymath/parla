# Optional Parakeet source enabler (G1)

This is an inactive source enabler, not a working or qualified backend. Whisper
remains the default, with the root tools5.9/macOS13.3/Intel package unchanged.
A manually saved Parakeet selection is retained and finitely unavailable. G2/G3
source exists (Hub selector, preparation actions and app producer); production
release, trust and qualification gates remain closed.
G2 must supply an immutable prepared installation lease;
G3 must supply an independently expected fresh trusted bundled product identity.
The default factory refuses before helper/native/model IO.

The real factory branch constructs ParakeetRecognition, the bounded parent driver
and a fixed app-owned arm64/macOS14 executable helper. The helper independently
compiles FluidAudio revision 503b4bd1bbf7220882de39fe8ae6716aae4132da with traits:[],
without a root dependency/import. One acquired session admits one batch worker;
there is no resident model or cross-acquisition/window reuse. When Parakeet fails
during an ordinary dictation, Parla makes one attempt with the saved Whisper model,
after the helper has exited. It never tries Apple Speech or Cloud, never rewrites
saved settings, and no other engine ever falls back to Parakeet. With Auto-detect
or a language other than English, the saved Whisper model must be multilingual.
See "When the chosen engine fails" in apple-speech-batch.md.

The local native chain sets ModelHub.offlineMode and logger console-off/.fault
before load/manager, then AsrModels.loadLocal(.v3,.int4,cpuAndNeuralEngine,
lowPrecisionAccumulation:true,encoderComputeUnits:nil),
AsrManager(ASRConfig(parallelChunkConcurrency:1),models:), fresh throwing
TdtDecoderState(await decoderLayerCount), array transcribe and awaited cleanup.
Prepare-load uses no synthetic inference. Requested compute is not observed ANE
assignment. The invoked TDT source has no direct print/fault call; its debug/info,
warning/error messages are below the configured threshold. Logger stderr-failure
print paths require console routing, which is disabled. Parent stderr is bounded
and discarded. CoreML/system/operational logging still needs native privacy
qualification. No general loader/download/recovery/compiler/cache purge is used.

The canonical contract and shared executable vectors are
fixtures/parakeet-helper-v1.json. Both independent packages compile the identical
small wire codec. Closed version/kind/length checks precede payload allocation;
PCM is finite mono16k Float32 [-1,1], <=9,600,000 samples, <=64KiB payload per
frame and one pending frame per channel. Terminal records are <=1MiB encoded
UTF8, one terminal plus complete input, EOF, exact identities and actual zero exit.
Unknown/truncated/trailing/duplicate/wrong-identity/nonzero-exit results fail the
whole pass. No transcript prefix is salvaged. Identity binds SDK/protocol/adapter,
helper/source/resource expectations, model revision/precision/manifest/integrity
strength/requested compute, OS scope, session/request and physical worker nonce.

Control stdin, framed stdout, discarded stderr and FD3 PCM are separate pipes.
The native parent uses fixed-path posix_spawn, explicit dup/close actions and
CLOEXEC-default; no shell/PATH/settings code path or provider environment. A single
serialized IO/exit queue uses nonblocking bounded IO and owns the child PID,
waitpid(WNOHANG)/EINTR and TERM/KILL escalation. Signal authority retires before a
reaping poll can make the PID reusable. Unknown exit remains owned/closed.
Handshake5s/load180s/batch120s logical monotonic limits expire at equality; cancel
grace2s precedes TERM, then another2s precedes KILL. These are acceptance/ownership
policies, not measured stop or runtime guarantees. Task cancellation revokes
publication; actual exit plus all IO/watchdog joins precede client/PCM/lease/queue
return. No queue abort slot is overwritten. Helper control-EOF handling is admitted
before model entry and invokes process self-exit independently of blocking load.
No process boundary, offline flag or empty environment is an OS network sandbox.

The fixed model is tdt-0.6b-v3-int4 from FluidInference model revision
7dd20fe6b1797d35f5e3307e8b1732d9a178edfe. The nonempty metadata descriptor contains
21 files / 335,745,501 declared bytes, metadata ID
ce1b4b64fc5616121f3a888b0e760f17e912fa550fbfb0d8e5379b015b793b8f.
Twelve expected LFS payload SHA256 values differ from nine expected Git blob SHA1
values (SHA1("blob <length>\0" + bytes)); no missing SHA256 was invented.
The local verifier rejects extra components (including CTC), symlinks, writable
or changed trees, wrong sizes/digests and hash-kind confusion. G1 leases in tests
replace installed/model IO; no model payload has been acquired or qualified.
Uniform reviewed release SHA256, terms and installation policy remain G2 gates.

**Dictation language** offers the 25 languages supported by Parakeet v3. A fixed choice filters by writing system. Languages that share a script can still appear in the result. **Auto-detect** allows all 25 languages without a filter. The model does not report a detected language. Parla refuses an unsupported saved or inherited language before recording. Choose another language or engine in General or the profile. Saved filters from older versions remain readable.

A legacy Whisper model override under inherited Parakeet requires an explicit engine choice. Dictionary words apply to cleanup only. Required prompts, preview windows, B57 offers, Hindi, translation, timing, confidence and acoustic enrollment are unsupported. Diagnostics export only finite engine, model, evidence and outcome values.

SDK Apache2.0 does not settle model terms. The CoreML card's CC-BY4.0 frontmatter
and Apache2.0 prose conflict; NVIDIA's pinned model card says CC-BY4.0. Attribution,
conversion/source links and selected-artifact terms require later review, with no
legal compatibility/redistribution conclusion. The acquisition-only exception for
NeMo normalization v0.3.1 does not permit its module/link/engine use or distribution;
its FST archive is not Parakeet ASR weights. Whole FluidAudio/FastCluster/Mach and
LuxTTS resources remain dependency inputs, with no ASR-only projection.

Fake-bottom source tests and test compilation do not qualify signed packaging,
fresh producer receipts, resource lookup/seals, native INT4/local load, controlEOF/
parent-death/bootstrap/FD/signals/exit behavior, offline or operational privacy,
oldOS/Intel launch, device quality/latency/RSS, or human speech. B16/B31 remain
PARTIAL; G2/G3 source exists, but the production release, trust and
native/device/offline/human qualification gates remain closed.
