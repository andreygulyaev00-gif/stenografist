#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
Tools/compile.sh -parse-as-library Sources/{AudioCapture,AudioImport,CallExport,Design,DictationHotKey,DictationTarget,Domain,FunctionKey,LivePipeline,Marks,PortableSpeech,SpeechBridge,Studio,VoiceHUD,VoiceTyping}.swift Tests/*.swift -o .build/tests
.build/tests "$@"
