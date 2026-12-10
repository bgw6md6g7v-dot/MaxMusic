# Contribuer à MaxMusic

Les essais sur un autre Mac, iPhone ou iPad sont bienvenus. Vous pouvez aussi proposer une correction de documentation ou une demande de fusion ciblée.

## Premières contributions

- Reproduire un problème d’import, de recherche, de reprise ou de découpe avec un fichier audio synthétique.
- Vérifier un problème d’accessibilité avec VoiceOver ou au clavier et décrire la commande concernée.
- Tester SoundShare entre deux appareils pris en charge. Indiquer le rôle de chacun, le transport utilisé et si l’écran était verrouillé.

## Vérifier une modification

Depuis la racine du dépôt, lancez les tests de la plateforme concernée.

```sh
zsh macos/Scripts/test.sh
zsh ios/Scripts/test.sh
```

Pour compiler, suivez les guides [macOS](macos/README.md) et [iPhone et iPad](ios/README.md). Signalez les essais effectués sur appareil et les comportements couverts uniquement par les tests automatisés.

Préférez un changement court. Joignez le résultat attendu, les commandes exécutées et les limites de vos vérifications. Pour un média de test, joignez un fichier synthétique ou une source dont la licence autorise le partage. Gardez les bibliothèques, les identifiants et les liens privés hors des tickets publics.
