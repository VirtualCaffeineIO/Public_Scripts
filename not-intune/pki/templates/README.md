# Exported certificate templates

This folder is where `Invoke-PkiTemplates.ps1 -Step Export` writes, and where `-Step Import` reads. `azure/Deploy-PkiAzure.ps1` does both for you. One JSON file per template, named after it.

It is empty on purpose. The template settings are not written in code, so the first set has to be built once in the Certificate Templates console from [P 5.1] steps 2 to 5, and exported from there.

A file holds the settings of a template. It does not hold its object identifier, which belongs to one forest, or its permissions, which come from `PkiEstate.psd1`.
