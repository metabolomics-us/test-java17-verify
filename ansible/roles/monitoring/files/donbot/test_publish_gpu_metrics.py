import unittest
from publish_gpu_metrics import render, status


class MetricsTests(unittest.TestCase):
    def test_labels_preserve_gpu_uuid_and_observed_identity(self):
        got = render('donbot\nnvidia_smi_gpu_info{uuid="GPU-abc",name="GPU"} 1\nnvidia_smi_temperature_gpu{uuid="GPU-abc"} 35\ngo_threads 5\n', 123)
        self.assertIn('nvidia_smi_gpu_info{uuid="GPU-abc",name="GPU",gpu_host="donbot"} 1', got)
        self.assertIn('donbot_gpu_collection_success{gpu_host="donbot"} 1', got)
        self.assertNotIn('go_threads', got)
        self.assertNotIn('fry', got)

    def test_wrong_host_is_not_accepted(self):
        with self.assertRaises(ValueError):
            render('fry\nnvidia_smi_gpu_info 1\n', 123)

    def test_no_gpu_samples_is_not_healthy(self):
        with self.assertRaises(ValueError):
            render('donbot\ngo_threads 5\n', 123)

    def test_malformed_and_conflicting_labels_rejected(self):
        for line in ['broken data three', 'nvidia_smi_gpu_info{gpu_host="fry"} 1']:
            with self.subTest(line=line), self.assertRaises(ValueError):
                render('donbot\n'+line+'\n', 123)

    def test_unknown_does_not_retain_gpu_measurements(self):
        got = status(0, 123)
        self.assertNotIn('nvidia_smi', got)
        self.assertIn('success{gpu_host="donbot"} 0', got)

    def test_unlabelled_sample(self):
        self.assertIn('nvidia_smi_gpu_info{gpu_host="donbot"} 1', render('donbot\nnvidia_smi_gpu_info 1', 123))


if __name__ == '__main__':
    unittest.main()
