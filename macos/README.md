# MaxMusic pour macOS

## Utilisation

**Recherche** s’ouvre sur **Titres**. Le sélecteur sous le champ permet de passer aux **Playlists**. Les correspondances de la bibliothèque apparaissent pendant la frappe. La touche Retour interroge le catalogue dans l’onglet sélectionné. Les cartes des genres et des ambiances lancent directement la recherche correspondante. Échap annule une recherche en cours depuis le champ.

La barre latérale donne accès à **Playlists**, **Morceaux**, **Artistes** et **Récents**. La page **Playlists** affiche les albums puis les playlists dans une même liste. Les commandes de tri et le champ de filtre s’appliquent aux playlists. Dans **Morceaux**, le bouton de filtre regroupe le tri et les favoris. Chaque titre offre les mêmes commandes de lecture et d’édition que dans les autres listes. **SoundShare** s’ouvre depuis la droite du lecteur. **Présentation → Basculer le mini-lecteur** réduit la fenêtre sans interrompre le titre. Les menus **Bibliothèque**, **Présentation** et **Lecture** regroupent les commandes clavier.

**Bibliothèque → Importer des fichiers audio…** (⌘O) copie les fichiers M4A, AAC et MP3 dans une playlist locale en conservant les originaux. La même action est accessible dans le menu Importer des playlists. Les titres importés peuvent être lus hors ligne, réordonnés dans la file et ajoutés aux favoris. Le format M3U8 de MaxMusic exporte les liens YouTube. Son export est indisponible pour les playlists qui contiennent des titres uniquement locaux.

Le lecteur macOS couvre la recherche, la file, les playlists et leurs pochettes, les titres hors ligne, l’édition audio, les commandes multimédias, le widget musical et SoundShare. La recherche interroge le catalogue public YouTube. Le moteur donne la priorité aux copies audio locales et détecte `yt-dlp`, `mpv` et `ffmpeg` dans les emplacements Homebrew lorsqu’une opération en dépend. Ces outils s’installent séparément avec `brew install yt-dlp mpv ffmpeg`.

## Installation et retour arrière

Le paquet ARM64 vise `/Applications/MaxMusic.app`. Son identifiant est `fr.rafael.MaxMusic` et sa version provient de `VERSION`. Il requiert macOS 14 ou ultérieur. Les styles Liquid Glass requièrent macOS 26 ou ultérieur.

Au premier lancement, MaxMusic copie la bibliothèque DashDocs et vérifie que la copie a abouti avant de l’ouvrir. Il réserve `~/Library/Application Support/MaxMusic/Musique` pour ses propres écritures. Le cache temporaire et les aperçus de recherche utilisent un dossier MaxMusic distinct. Les préférences musicales, le profil et les amis sont repris une fois. Les secrets SoundShare restent dans le Trousseau. Si macOS affiche une demande du Trousseau pour la nouvelle application, vérifiez l’identité de l’application avant de lui accorder l’accès.

Ajoutez le widget **MaxMusic** depuis la galerie WidgetKit. Il utilise sa propre extension et son propre état de lecture. Les anciens widgets musicaux associés à DashDocs doivent être remplacés dans la galerie.

Les données historiques demeurent sous `~/Library/Application Support/DashDocs/Musique`. Pour revenir à une ancienne installation, conservez la sauvegarde de l’ancien paquet DashDocs et les données de bibliothèque des deux applications. Les changements effectués après la séparation appartiennent à leur application respective.

## Construire et vérifier

Sur un Mac Apple Silicon avec Xcode 26 ou ultérieur :

```sh
zsh Scripts/test.sh
zsh Scripts/build-package.sh
```

`dist/` contient le PKG et le ZIP du bundle. Les scripts construisent et vérifient les fichiers sans les installer. Le paquet de préversion porte une signature locale et n’est pas notarié.

Les tests couvrent la migration en dossier isolé, les pochettes, la persistance, la lecture locale, l’édition qui préserve l’original et les transports SoundShare sur des médias synthétiques. Le réseau local en boucle et le Bluetooth simulé permettent des tests répétables. Les autorisations système, les AirPods et la liaison physique avec un iPhone se vérifient sur les appareils.

## Cache et lecture hors ligne

Le cache de lecture récente garde jusqu’à six titres pendant 24 heures et occupe au plus 32 Mio après nettoyage. Les téléchargements hors ligne, les imports et leurs montages utilisent un stockage distinct. La recherche publique traite les métadonnées en mémoire sans enregistrer la page HTML dans un fichier temporaire.

## Mesure de l’empreinte sur MacBook Air M2

Le 10 décembre 2026, `footprint --noCategories -p PID` a relevé l’empreinte physique du processus du bundle privé sur trois lancements. Trois échantillons par phase. L’essai utilise un fichier AAC synthétique de 25 secondes, volume coupé, bibliothèque isolée, sans fenêtre, découverte SoundShare ni commandes multimédias système. Aucun auxiliaire de lecture n’est nécessaire dans ce scénario AVAudioPlayer.

| Phase | Médiane | Pic |
| --- | ---: | ---: |
| Lecteur initialisé | 20 Mo | 21 Mo |
| Lecture AAC locale | 22 Mo | 22 Mo |

Ces chiffres isolent le coût de la lecture native. Ils ne mesurent ni la fenêtre visible, ni la recherche en ligne, ni le processus WidgetKit, ni un relais Bluetooth physique, ni un gain global par rapport à DashDocs.
