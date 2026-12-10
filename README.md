# MaxMusic

MaxMusic est un lecteur audio natif pour Mac, iPhone et iPad. Importez vos pistes, organisez votre écoute et accédez à vos fichiers hors connexion.

## Plateformes

| Plateforme | Fonctions de cette version |
| --- | --- |
| Mac | Import de fichiers audio, recherche de titres locaux, file persistante, répétition et export d’extraits M4A. |
| iPhone et iPad | Import, playlists, découpe avec conservation de l’original, écoute hors connexion et recherche dans les catalogues compatibles. SoundShare permet l’écoute entre appareils compatibles à proximité. |

## Construire

Un Mac avec Xcode initialisé est requis. La compilation iOS utilise le SDK 26 ou ultérieur et cible iOS et iPadOS 17 ou ultérieur. Les instructions détaillées figurent dans les guides de chaque plateforme.

- [macOS](macos/README.md)
- [iPhone et iPad](ios/README.md)
- [Confidentialité et droits des pistes](docs/confidentialite.md)

Les paquets locaux servent aux essais. L’installation iOS sur un appareil exige une signature et un profil de provisionnement. Une signature de compilation locale ne vaut ni notarisation macOS ni validation App Store. La recherche mobile utilise l’API Openverse. MaxMusic est une application indépendante, sans aval ni certification d’Openverse. [Conditions d’Openverse](https://docs.openverse.org/terms_of_service.html)

## Vérification

Signalez un problème avec la version de MaxMusic, le modèle, la version du système, le type de source et les étapes de reproduction. Pour SoundShare, précisez le rôle de chaque appareil et la liaison utilisée. Omettez les informations de compte, les liens privés et les bibliothèques personnelles.
