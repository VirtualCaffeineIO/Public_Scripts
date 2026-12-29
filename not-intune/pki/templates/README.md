# Exported certificate templates (optional)

You do not need anything in this folder. `Invoke-PkiTemplates.ps1 -Step Create` makes the five templates itself, from the built-in ones and the settings in `PkiEstate.psd1`.

Use it when you have edited the templates in the console and want the same ones in another forest. `-Step Export` writes one JSON file per template here, and `-Step Import` creates them from those files. `azure/Deploy-PkiAzure.ps1` imports when it finds a file for every template and creates them otherwise.

A file holds the settings of a template. It does not hold its object identifier, which belongs to one forest, or its permissions, which come from `PkiEstate.psd1`.
