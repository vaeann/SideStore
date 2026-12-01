import UIKit

class ViewController: UIViewController {
    @IBOutlet weak var codeLabel: UILabel!

    override func viewDidLoad() {
        super.viewDidLoad()
        codeLabel.text = NSLocalizedString("Code Label", comment: "")
    }
}
