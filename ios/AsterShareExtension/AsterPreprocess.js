// Patch M5 P1 (memory-import-m5 SPEC §3.4): Safari JavaScript preprocessing for the "Aster" share extension.
// Runs in the wearer's own signed-in page and returns only what the share needs. Nothing is sent anywhere from here:
// the extension seals the result into the encrypted inbox like any other item.
var AsterPreprocess = function() {};

AsterPreprocess.prototype = {
    run: function(args) {
        var body = document.body ? (document.body.innerText || "") : "";
        args.completionFunction({
            "title": document.title || "",
            "url": location.href,
            "text": body.slice(0, 200000),
            "hasPassword": !!document.querySelector("input[type=password]")
        });
    },
    finalize: function(args) {}
};

var ExtensionPreprocessingJS = new AsterPreprocess();
