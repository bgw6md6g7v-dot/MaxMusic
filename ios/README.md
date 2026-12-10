# MaxMusic pour iPhone et iPad

MaxMusic lit vos fichiers audio et les titres proposés par Audius, Openverse et Wikimedia Commons. Il permet de créer des playlists, d’écouter hors connexion et de découper une piste importée en conservant l’original.

La recherche utilise l’API Openverse. MaxMusic est une application indépendante et ne bénéficie d’aucun aval ni certification d’Openverse. Lorsque le catalogue fournit un lien de licence ou de provenance, le menu du résultat permet de consulter ces informations. Vérifiez la licence originale avant de réutiliser un titre. [Conditions d’Openverse](https://docs.openverse.org/terms_of_service.html)

## Utilisation

1. Touchez **Importer** pour copier un fichier audio depuis Fichiers dans la bibliothèque de MaxMusic.
2. Saisissez un titre ou un artiste sous **Recherche**. Le bouton **Playlists** interroge Audius. Vous pouvez aussi coller l’URL HTTPS directe d’un fichier audio que vous êtes autorisé à écouter.
3. Lancez la lecture depuis un résultat ou ajoutez le titre à une playlist. Pour écouter hors connexion, téléchargez les titres dont la source autorise une copie. Conservez l’attribution et suivez la licence de la piste.
4. Dans la bibliothèque, ouvrez le menu d’une piste éditable pour la découper ou restaurer sa version originale.

Sur iPad, la bibliothèque et le lecteur peuvent rester côte à côte. Les commandes de lecture sont aussi accessibles sur l’écran verrouillé. La perte d’une sortie audio suspend la lecture.

## SoundShare

Ouvrez **SoundShare** pour voir les appareils à proximité et rejoindre une écoute en cours. Touchez **Mon profil** pour modifier votre nom ou votre photo. Une pastille verte indique la proximité et une pastille bleue indique une écoute en cours.

SoundShare peut utiliser le réseau local, le Wi-Fi direct ou, pour une liaison compatible, le Bluetooth LE. Autorisez les accès demandés par iOS sur les deux appareils. Partagez uniquement les pistes dont vous possédez les droits ou dont la licence autorise le partage. Les sources réservées à la lecture simple restent protégées par les contrôles du lecteur.

## Construire et vérifier

Prérequis de compilation · macOS et Xcode initialisé avec le SDK iOS 26 ou ultérieur. La cible de déploiement est **iOS et iPadOS 17 ou ultérieur**.

Depuis la racine du dépôt MaxMusic :

```sh
zsh ios/Scripts/test.sh
zsh ios/Scripts/build-ipa.sh
```

Le fichier `ios/dist/MaxMusic-iOS-<version>-public.ipa` est optimisé pour la taille et contient un exécutable ARM64. Le script contrôle l’architecture, la signature locale, les métadonnées iPhone et iPad et l’intégrité de l’archive. La compilation publique utilise le SDK Apple et les ressources du dépôt. Le projet reste compilable sans les fichiers de l’édition privée.

La signature ad hoc vérifie le paquet en local. Pour installer l’IPA sur un appareil, il faut la signer avec une identité Apple et un profil de provisionnement adaptés. L’identifiant `fr.rafael.MaxMusic.public` sépare les préférences et la bibliothèque de toute installation personnelle de MaxMusic. Importez vos pistes depuis leurs fichiers source pour alimenter cette bibliothèque.

Avant une diffusion, contrôlez sur iPhone et iPad le paysage, la restauration de la bibliothèque après relance, l’écoute sur écran verrouillé, les gestes AirPods, et la continuité d’une session SoundShare sur Wi-Fi puis sur Bluetooth. Les tests synthétiques du dépôt couvrent l’import local, la persistance, le retrait d’une copie et le rejet des téléchargements partiels.

## Organisation des sources

| Dossier | Responsabilité |
| --- | --- |
| `Sources/` | Interface SwiftUI, lecture AVFoundation, bibliothèque locale et catalogues. |
| `Shared/` | Édition audio et transport SoundShare pour la compilation indépendante d’iOS. |
| `Assets/` | Icône et monogramme de MaxMusic. |
| `Scripts/` | Construction de l’IPA et exécution des contrôles locaux. |
| `Tests/` | Scénarios reproductibles avec un fichier audio synthétique. |

La recherche envoie les termes saisis aux catalogues externes concernés. SoundShare annonce le profil choisi aux appareils compatibles à portée lorsque la découverte est active. Les copies importées, les playlists et leurs métadonnées sont enregistrées dans la bibliothèque locale de l’app.
