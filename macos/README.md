# MaxMusic pour macOS

MaxMusic lit vos fichiers audio dans une fenêtre native. Ajoutez vos fichiers à la file d’écoute, reprenez la lecture à un autre endroit, répétez une piste ou enregistrez un extrait au format M4A. La file d’écoute est conservée entre les lancements. Les fichiers d’origine restent dans leur dossier.

## Utiliser le lecteur

- Ouvrez MaxMusic et choisissez **Ajouter des fichiers audio…** ou appuyez sur `⌘O`.
- Saisissez un nom dans **Rechercher un titre** pour filtrer les fichiers audio déjà ajoutés. La recherche préserve l’ordre de lecture et les titres homonymes.
- Sélectionnez un titre pour le lire. Utilisez le curseur pour modifier la position.
- Dans le menu d’un titre, choisissez **Exporter un extrait…**. Indiquez le début et la fin en secondes, puis sélectionnez un nouveau fichier de destination.

Le lecteur utilise les formats pris en charge par AVFoundation, dont MP3, AAC/M4A et WAV. Si un dossier est déplacé, ajoutez de nouveau les fichiers depuis leur nouvel emplacement.

## Compiler sur Mac

Mac Apple Silicon, macOS 14 ou ultérieur et Xcode 26 ou ultérieur. Depuis ce dossier :

```sh
zsh Scripts/test.sh
zsh Scripts/build.sh
```

L’archive ARM64 apparaît dans `dist/`. Le script applique une signature locale par défaut. Pour distribuer un binaire via GitHub avec les contrôles Gatekeeper, produire une version signée Developer ID et notariée. Le code se compile également avec `swift build -c release`.

## Architecture et données

- `LocalPlayer.swift` gère un seul `AVAudioPlayer`, la file d’écoute et sa persistance atomique.
- `AudioExcerpt.swift` exporte la plage demandée via AVFoundation et réserve un nom de sortie sans écrasement.
- `MaxMusicLocalApp.swift` contient la fenêtre SwiftUI et les commandes macOS.
- Les chemins de la file sont stockés sous `~/Library/Application Support/MaxMusic Local/Queue.json`. Cette édition fonctionne hors ligne et ne lance aucun service d’arrière-plan.

Les tests créent un WAV synthétique et vérifient la lecture, le déplacement dans la timeline, la recherche locale, la réouverture de la file, la préservation de l’original et l’export M4A.
